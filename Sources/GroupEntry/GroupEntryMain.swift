import AppKit
import Darwin

/// A regular, windowless application. LaunchServices creates its native Dock
/// and Command-Tab entry; the host observes normal workspace activation.
@main
private final class GroupEntryMain: NSObject, NSApplicationDelegate {
    private var parentExit: DispatchSourceProcess?

    static func main() {
        let args = ProcessInfo.processInfo.arguments
        guard let option = args.firstIndex(of: "--trifold-parent"), option + 1 < args.count,
              let pid = pid_t(args[option + 1]), pid > 1, pid != getpid() else { return }
        guard kill(pid, 0) == 0 else { cleanBundle(); return }
        let delegate = GroupEntryMain()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { NSApplication.shared.terminate(nil) }
        delegate.parentExit = source
        source.activate()
        // Cover a parent exiting while the dispatch source was being created.
        guard kill(pid, 0) == 0 else { cleanBundle(); return }
        let app = NSApplication.shared
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        parentExit?.cancel()
        Self.cleanBundle()
    }

    private static func cleanBundle() {
        // When the host has already exited, no parent remains to clean its cache.
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let entry = bundle.deletingLastPathComponent(), session = entry.deletingLastPathComponent()
        let prefix = "TrifoldEntries-"
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard bundle.lastPathComponent == "Trifold.app", UUID(uuidString: entry.lastPathComponent) != nil,
              session.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(session.lastPathComponent.dropFirst(prefix.count))) != nil,
              session.deletingLastPathComponent().standardizedFileURL.path == tmp.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: bundle)
        _ = rmdir(entry.path)
        _ = rmdir(session.path)
    }
}
