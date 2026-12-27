import Foundation
import ServiceManagement

enum DesktopPreferences {
    static let showContainerNamesKey = "showContainerNames"
    static let showInMenuBarKey = "showInMenuBar"
    static let terminalFontSizeKey = "terminalFontSize"
    static let defaultTerminalFontSize = 12
    static let terminalFontSizeRange = 8...24

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            showContainerNamesKey: true,
            showInMenuBarKey: true,
        ])
    }

    static var showContainerNames: Bool {
        UserDefaults.standard.bool(forKey: showContainerNamesKey)
    }

    static var showInMenuBar: Bool {
        get { UserDefaults.standard.bool(forKey: showInMenuBarKey) }
        set { UserDefaults.standard.set(newValue, forKey: showInMenuBarKey) }
    }

    /// Login-item registration via `SMAppService.mainApp`. Skipped under XCTest.
    enum LoginItem {
        static var isUnderTest: Bool {
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                || NSClassFromString("XCTestCase") != nil
        }

        static var status: SMAppService.Status {
            SMAppService.mainApp.status
        }

        /// On when registered or awaiting approval (so the user can revoke a pending request).
        static var isEnabled: Bool {
            status == .enabled || status == .requiresApproval
        }

        static var statusDetail: String? {
            switch status {
            case .enabled: nil
            case .notRegistered: nil
            case .requiresApproval:
                "Requested — approve in System Settings → General → Login Items & Extensions, or turn off to withdraw."
            case .notFound:
                "The app must be installed where macOS can manage login items."
            @unknown default:
                "Login item status is unavailable."
            }
        }

        static func setEnabled(_ enabled: Bool) throws {
            guard !isUnderTest else { return }
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        }
    }
}
