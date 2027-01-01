import AppKit
import Logging

if let bundleURL = FormerName.moveApp(at: Bundle.main.bundleURL),
   (try? AppRelauncher.relaunch(bundleURL: bundleURL, terminate: {})) != nil {
    exit(0)
}
// Before the first line is logged, because the log is in one of them.
FormerName.moveFolders(in: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0])

LoggingSystem.bootstrap {
    MultiplexLogHandler([
        OSLogHandler(label: $0),
        FileLogHandler(label: $0),
        StreamLogHandler.standardError(label: $0),
    ])
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let delegate = AppDelegate()
app.delegate = delegate
app.run()
