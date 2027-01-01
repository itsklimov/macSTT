import Logging
import ServiceManagement

@MainActor
enum LaunchAtLogin {
    /// Only an installed app can be a login item, not a development build.
    static let isAvailable = Bundle.main.bundlePath.hasSuffix(".app")

    private static let logger = Logger(label: "com.wixfi.stt.app")

    static var isOn: Bool {
        isAvailable && [.enabled, .requiresApproval].contains(SMAppService.mainApp.status)
    }

    /// The user turned macSTT off in System Settings, and only there it can be turned on again.
    static var needsApproval: Bool {
        isAvailable && SMAppService.mainApp.status == .requiresApproval
    }

    static func set(_ isOn: Bool) {
        do {
            if isOn {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            logger.error("Failed to update launch at login: \(error)")
        }
    }

    static func openApproval() {
        SMAppService.openSystemSettingsLoginItems()
    }

    static func shouldRegisterAfterPermissionRelaunch(isAppBundle: Bool, status: SMAppService.Status) -> Bool {
        isAppBundle && status == .notRegistered
    }

    static func turnOnAfterPermissionRelaunch() {
        guard shouldRegisterAfterPermissionRelaunch(isAppBundle: isAvailable, status: SMAppService.mainApp.status) else { return }
        set(true)
    }
}
