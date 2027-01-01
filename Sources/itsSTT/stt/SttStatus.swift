enum SttModelBackend: Sendable, Equatable {
    case cpu
    case neuralEngine

    var displayName: String {
        switch self {
        case .cpu:
            "CPU"
        case .neuralEngine:
            "Neural Engine"
        }
    }
}

enum SttPreparationPhase: Sendable, Equatable {
    case checkingModelCache
    case downloadingModels(percent: Int)
    case loadingModels
}

enum SttStatus: Sendable, Equatable {
    case idle
    case preparing(SttPreparationPhase)
    case ready
    case error(String)

    var canStartCapture: Bool {
        self == .ready
    }


    var isPreparing: Bool {
        if case .preparing = self { return true }
        return false
    }
}

/// The one thing the user needs to know right now. The settings window and the menu show exactly this.
enum AppMoment: Sendable, Equatable {
    case failed(String)
    case needsAccess
    case downloading(percent: Int)
    case gettingReady
    case needsShortcut
    case ready(shortcut: String)
    case listening(shortcut: String)

    init(status: SttStatus, permissions: PermissionSnapshot, triggers: [TriggerBinding], isListening: Bool) {
        if case .error(let message) = status {
            self = .failed(message)
        } else if permissions.requiresAttention {
            self = .needsAccess
        } else if case .preparing(.downloadingModels(let percent)) = status {
            self = .downloading(percent: percent)
        } else if !status.canStartCapture {
            self = .gettingReady
        } else if let shortcut = triggers.first?.displayName {
            self = isListening ? .listening(shortcut: shortcut) : .ready(shortcut: shortcut)
        } else {
            self = .needsShortcut
        }
    }

    /// The words around the shortcut, which the settings window draws as a key.
    var phrase: (lead: String, shortcut: String?, tail: String) {
        switch self {
        case .failed(let message): (message, nil, "")
        case .needsAccess: ("Allow access to start", nil, "")
        case .downloading(let percent): ("Downloading speech model, \(percent)%", nil, "")
        case .gettingReady: ("Getting ready…", nil, "")
        case .needsShortcut: ("Add a shortcut to start", nil, "")
        case .ready(let shortcut): ("Press", shortcut, "and speak")
        case .listening(let shortcut): ("Press", shortcut, "again to type")
        }
    }

    var text: String {
        let phrase = phrase
        guard let shortcut = phrase.shortcut else { return phrase.lead }
        return "\(phrase.lead) \(shortcut) \(phrase.tail)"
    }
}
