import AppKit

/// The shortcuts as keys. Each can be removed, and a new one is recorded by pressing it.
@MainActor
final class TriggerRecorderView: NSStackView {
    private static let keysPerLine = 3

    var onTriggerChanged: (() -> Void)?
    var onRecordingChanged: ((Bool) -> Void)?
    private(set) var triggers: [TriggerBinding]

    private var isRecording = false
    private var eventMonitor: Any?

    init(initialTriggers: [TriggerBinding]) {
        triggers = initialTriggers
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .trailing
        spacing = 6
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return stopRecording() }
        // Shortcuts are off while one is being recorded, so a forgotten recording must not stay open.
        NotificationCenter.default.addObserver(
            self, selector: #selector(stopRecording), name: NSWindow.didResignKeyNotification, object: window
        )
    }

    func setTriggers(_ triggers: [TriggerBinding]) {
        self.triggers = triggers
        rebuild()
    }

    func removeTrigger(at index: Int) {
        guard triggers.indices.contains(index) else { return }
        triggers.remove(at: index)
        rebuild()
        onTriggerChanged?()
    }

    private func rebuild() {
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        var keys: [NSView]
        if isRecording {
            keys = [makeRecordingKey()]
        } else {
            keys = triggers.enumerated().map { index, trigger in
                KeyView(
                    text: trigger.displayName,
                    action: makeIconButton("xmark", label: "Remove \(trigger.displayName)", action: #selector(removeClicked), tag: index)
                )
            }
            keys.append(makeIconButton("plus", label: "Add shortcut", action: #selector(startRecording), size: 12))
        }
        for start in stride(from: 0, to: keys.count, by: Self.keysPerLine) {
            let line = NSStackView(views: Array(keys[start..<min(start + Self.keysPerLine, keys.count)]))
            line.spacing = 6
            addArrangedSubview(line)
        }
        fade()
    }

    private func makeRecordingKey() -> NSView {
        KeyView(
            text: "Press a key or mouse button",
            isWaiting: true,
            action: makeIconButton("xmark", label: "Cancel", action: #selector(stopRecording))
        )
    }

    private func makeIconButton(_ symbol: String, label: String, action: Selector, tag: Int = 0, size: CGFloat = 8) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .semibold))
        let button = NSButton(image: image ?? NSImage(), target: self, action: action)
        button.isBordered = false
        button.contentTintColor = Palette.muted
        button.tag = tag
        button.toolTip = label
        button.widthAnchor.constraint(equalToConstant: size + 10).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }

    @objc private func removeClicked(_ sender: NSButton) {
        removeTrigger(at: sender.tag)
    }

    @objc private func startRecording() {
        guard !isRecording else { return }
        isRecording = true
        onRecordingChanged?(true)
        rebuild()

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.record(event) }
            return nil
        }
    }

    private func record(_ event: NSEvent) {
        let escape = 53
        let isKey = event.type == .keyDown
        guard !isKey || event.keyCode != escape else { return stopRecording() }

        let trigger: TriggerBinding = isKey
            ? .keyboard(keyCode: Int(event.keyCode), modifiers: UInt(event.modifierFlags.rawValue) & TriggerBinding.modifierMask)
            : .mouseButton(event.buttonNumber)
        let isNew = !triggers.contains(trigger)
        if isNew { triggers.append(trigger) }
        stopRecording()
        if isNew { onTriggerChanged?() }
    }

    @objc private func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        eventMonitor.map(NSEvent.removeMonitor)
        eventMonitor = nil
        onRecordingChanged?(false)
        rebuild()
    }
}

/// A key from the keyboard, with an optional button inside.
@MainActor
final class KeyView: NSBox {
    /// Waits for the user to press something.
    private let isWaiting: Bool

    init(text: String, fontSize: CGFloat = 12, isWaiting: Bool = false, action: NSButton? = nil) {
        self.isWaiting = isWaiting
        super.init(frame: .zero)
        boxType = .custom
        titlePosition = .noTitle
        cornerRadius = 6
        borderWidth = 1
        contentViewMargins = .zero
        borderColor = isWaiting ? .controlAccentColor : Palette.hairline
        fillColor = isWaiting ? .controlAccentColor.withAlphaComponent(0.10) : Palette.key

        let label = NSTextField(labelWithString: text)
        label.textColor = isWaiting ? Palette.muted : Palette.ink
        label.font = .systemFont(ofSize: fontSize, weight: .medium)
        // Symbols such as ⌃⌥ need more air between them than letters.
        if text.first?.isLetter == false {
            label.attributedStringValue = NSAttributedString(string: text, attributes: [.kern: 1, .font: label.font!])
        }
        let content = NSStackView(views: [label] + (action.map { [$0] } ?? []))
        content.spacing = 1
        content.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: action == nil ? 8 : 3)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])
        // A box does not take its width from its content.
        widthAnchor.constraint(equalToConstant: ceil(content.fittingSize.width) + 2).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, isWaiting, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        wantsLayer = true
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.6
        pulse.duration = 0.7
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer?.add(pulse, forKey: "pulse")
    }
}

extension NSView {
    /// Blends the next change of this view into the current picture.
    func fade() {
        guard window != nil else { return }
        wantsLayer = true
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.2
        layer?.add(fade, forKey: "fade")
    }
}
