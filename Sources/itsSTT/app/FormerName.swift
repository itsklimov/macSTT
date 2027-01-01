import Foundation

/// The app was called macSTT until version 0.1.17. An update replaces what is inside the app but keeps the name of
/// its file, so the first run after it moves the app and its folders to the new name.
enum FormerName {
    private static let old = "macSTT"
    private static let new = "itsSTT"

    /// Returns the new place of the app, or `nil` when it already has the new name or has to stay where it is.
    static func moveApp(at url: URL, files: FileManager = .default) -> URL? {
        guard url.lastPathComponent == "\(old).app" else { return nil }
        let destination = url.deletingLastPathComponent().appendingPathComponent("\(new).app", isDirectory: true)
        return (try? files.moveItem(at: url, to: destination)) == nil ? nil : destination
    }

    /// The speech models are large, so they are moved instead of being downloaded again.
    static func moveFolders(in library: URL, files: FileManager = .default) {
        for folder in ["Application Support", "Logs"] {
            let parent = library.appendingPathComponent(folder)
            try? files.moveItem(at: parent.appendingPathComponent(old), to: parent.appendingPathComponent(new))
        }
        let logs = library.appendingPathComponent("Logs/\(new)")
        for name in (try? files.contentsOfDirectory(atPath: logs.path)) ?? [] where name.hasPrefix("\(old)-") {
            let newName = new + name.dropFirst(old.count)
            try? files.moveItem(at: logs.appendingPathComponent(name), to: logs.appendingPathComponent(newName))
        }
    }
}
