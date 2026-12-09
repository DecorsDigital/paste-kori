import Foundation

struct ScreenshotPasteSettings {
    private let domain: String
    private let reload: () throws -> Void
    private static let keys = ["target", "show-thumbnail"]

    init(domain: String = "com.apple.screencapture", reload: @escaping () throws -> Void = {
        try reloadScreenshotShortcuts()
    }) {
        self.domain = domain
        self.reload = reload
    }

    var enabled: Bool {
        let values = snapshot()
        return values["target"] as? String == "clipboard" && values["show-thumbnail"] as? Bool == false
    }

    func enable() throws -> [String: Any] {
        let previous = snapshot()
        do {
            try restore(["target": "clipboard", "show-thumbnail": false])
        } catch {
            try? restore(previous)
            throw error
        }
        return previous
    }

    func restore(_ previous: [String: Any]) throws {
        let values = previous.filter { Self.keys.contains($0.key) }
        let absent = Self.keys.filter { values[$0] == nil }
        CFPreferencesSetMultiple(values as CFDictionary, absent as CFArray, domain as CFString,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try reload()
    }

    private func snapshot() -> [String: Any] {
        CFPreferencesCopyMultiple(Self.keys as CFArray, domain as CFString,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
    }

    private static func reloadScreenshotShortcuts() throws {
        // The menu-bar process reloads the keyboard screenshot preferences when it restarts.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        process.arguments = ["-TERM", "-u", String(getuid()), "-x", "SystemUIServer"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit,
              process.terminationStatus == 0 || process.terminationStatus == 1 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
