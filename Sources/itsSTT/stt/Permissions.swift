enum PermissionState: String, Sendable, Equatable {
    case granted
    case notDetermined
    case denied
}

struct PermissionSnapshot: Sendable, Equatable {
    var microphone: PermissionState
    var accessibility: PermissionState

    var allGranted: Bool {
        microphone == .granted &&
        accessibility == .granted
    }

    var requiresAttention: Bool {
        !allGranted
    }
}
