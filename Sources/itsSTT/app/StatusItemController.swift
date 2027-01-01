import AppKit

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let sttActor: SttActor
    private let updater: AppUpdater?
    private let openSettings: @MainActor () -> Void

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let momentItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let untypedTextItem = NSMenuItem(title: "Copy Text That Wasn’t Typed", action: #selector(copyUntypedText), keyEquivalent: "")
    private let updateItem = NSMenuItem(title: "", action: #selector(updateItemSelected), keyEquivalent: "")

    private var observers: [Task<Void, Never>] = []
    private var status = SttStatus.idle
    private var permissions = PermissionSnapshot(microphone: .notDetermined, accessibility: .notDetermined)
    private var isListening = false
    private var untypedText: String?

    init(
        sttActor: SttActor,
        updater: AppUpdater?,
        openSettings: @escaping @MainActor () -> Void
    ) {
        self.sttActor = sttActor
        self.updater = updater
        self.openSettings = openSettings
        super.init()
        setupMenu()
        observeState()
    }

    func shutdown() {
        observers.forEach { $0.cancel() }
    }

    func menuWillOpen(_ menu: NSMenu) {
        render()
        refreshUpdateItem()
    }

    func refreshUpdateItem() {
        guard let updater else { return }
        updateItem.title = updater.state.menuTitle
        updateItem.isEnabled = !updater.state.isBusy
    }

    private func setupMenu() {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        momentItem.isEnabled = false

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(settingsItemSelected), keyEquivalent: ",")
        let quitItem = NSMenuItem(title: "Quit itsSTT", action: #selector(quit), keyEquivalent: "q")
        let items = [
            momentItem, untypedTextItem, .separator(),
            settingsItem, updater == nil ? nil : updateItem, .separator(),
            quitItem,
        ]
        for item in items.compactMap({ $0 }) {
            item.target = self
            menu.addItem(item)
        }
        statusItem.menu = menu
        render()
        refreshUpdateItem()
    }

    private func render() {
        let triggers = SttConfig.load().triggers
        let moment = AppMoment(status: status, permissions: permissions, triggers: triggers, isListening: isListening)
        momentItem.title = moment.text
        untypedTextItem.isHidden = untypedText == nil

        statusItem.button?.image = Self.makeIcon(isListening: isListening)
        switch moment {
        case .ready, .listening: statusItem.button?.appearsDisabled = false
        default: statusItem.button?.appearsDisabled = true
        }
    }

    /// The letters "stt". While the app listens, they are cut out of a filled shape.
    private static func makeIcon(isListening: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 28, height: 18), flipped: false) { bounds in
            let text = NSAttributedString(string: "stt", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)])
            if isListening {
                NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
                NSGraphicsContext.current?.compositingOperation = .destinationOut
            }
            text.draw(at: NSPoint(x: (bounds.width - text.size().width) / 2, y: (bounds.height - text.size().height) / 2))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = isListening ? "itsSTT, listening" : "itsSTT"
        return image
    }

    private func observeState() {
        observers = [
            observe({ await $0.statusUpdates() }) { $0.status = $1 },
            observe({ await $0.permissionUpdates() }) { $0.permissions = $1 },
            observe({ await $0.listeningUpdates() }) { $0.isListening = $1 },
            observe({ await $0.pendingTranscriptUpdates() }) { $0.untypedText = $1?.text },
        ]
    }

    private func observe<Value: Sendable>(
        _ updates: @escaping @Sendable (SttActor) async -> AsyncStream<Value>,
        apply: @escaping @MainActor (StatusItemController, Value) -> Void
    ) -> Task<Void, Never> {
        Task { [weak self, sttActor] in
            for await value in await updates(sttActor) {
                guard let self, !Task.isCancelled else { return }
                apply(self, value)
                render()
            }
        }
    }

    @objc private func settingsItemSelected() {
        openSettings()
    }

    @objc private func copyUntypedText() {
        guard let untypedText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(untypedText, forType: .string)
    }

    @objc private func updateItemSelected() {
        guard let updater else { return }
        if updater.state.canInstall {
            updater.install()
        } else {
            openSettings()
            updater.check()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
