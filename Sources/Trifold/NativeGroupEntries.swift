import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers
import os.log

/// LaunchServices owns the native switcher entries. Only a workspace activation
/// of an exact process launched by this host can invoke its group.
final class NativeGroupEntries {
    private final class Entry {
        let id: UUID
        let members: [String]
        let directory: URL
        let attempt: Int
        var app: NSRunningApplication?
        var switcherIcon: NSImage?
        var launching = false
        var pendingActivation: NSRunningApplication?
        var retryAfter: TimeInterval?
        var readyAt: TimeInterval = 0
        var bundle: URL { directory.appendingPathComponent("Trifold.app", isDirectory: true) }
        var identifier: String { "org.trifoldapp.Trifold.group." + id.uuidString.lowercased() }

        init(id: UUID, members: [String], root: URL, attempt: Int) {
            self.id = id
            self.members = members
            self.attempt = attempt
            directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        }

        func matches(_ running: NSRunningApplication) -> Bool {
            running.bundleIdentifier == identifier &&
                running.bundleURL?.resolvingSymlinksInPath().path == bundle.resolvingSymlinksInPath().path
        }
    }

    private let onSelect: (UUID) -> Void
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("TrifoldEntries-" + UUID().uuidString, isDirectory: true)
    private let builder = DispatchQueue(label: "org.trifoldapp.Trifold.build-entry", qos: .userInitiated)
    private let log = OSLog(subsystem: "org.trifoldapp.Trifold", category: "group-entries")
    private var entries: [UUID: Entry] = [:]
    private var desired: [UUID: [NSRunningApplication]] = [:]
    private var observers: [NSObjectProtocol] = []
    private var lastSelected: pid_t?

    init(onSelect: @escaping (UUID) -> Void) { self.onSelect = onSelect }

    func sync(_ groups: [(id: UUID, apps: [NSRunningApplication])]) {
        observeIfNeeded()
        desired = Dictionary(groups.filter { !$0.apps.isEmpty }.map { ($0.id, $0.apps) }, uniquingKeysWith: { first, _ in first })
        for (id, entry) in entries where desired[id] == nil {
            entries.removeValue(forKey: id)
            retire(entry)
        }
        for (id, apps) in desired {
            let members = apps.prefix(3).map { $0.bundleIdentifier ?? $0.bundleURL?.path ?? "pid:\($0.processIdentifier)" }
            if let previous = entries[id] {
                if previous.members == members,
                   previous.retryAfter.map({ ProcessInfo.processInfo.systemUptime >= $0 }) != true { continue }
                entries.removeValue(forKey: id)
                retire(previous)
            }
            create(id: id, members: members, apps: apps, attempt: 0)
        }
    }

    func icon(for id: UUID) -> NSImage? { entries[id]?.switcherIcon }

    func stop() {
        desired.removeAll()
        let previous = entries
        entries.removeAll()
        for entry in previous.values { retire(entry) }
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
        lastSelected = nil
        _ = rmdir(root.path)
    }

    private func observeIfNeeded() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                if self.lastSelected != pid { self.lastSelected = nil }
                guard let entry = self.entries.values.first(where: { ($0.app?.processIdentifier == pid || $0.launching) && $0.matches(app) }) else { return }
                if entry.launching {
                    // A user can pick the new Dock tile before openApplication
                    // returns. Remember the event, but trust only the PID in
                    // LaunchServices' completion, never the bundle ID alone.
                    entry.pendingActivation = app
                    return
                }
                // Let Workspace settle its frontmostApplication cache. A stale
                // activation cannot steal focus once the user has moved on.
                DispatchQueue.main.async { [weak self] in self?.select(entry, ifFront: app) }
            },
            center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let entry = self.entries.values.first(where: { $0.app?.processIdentifier == app.processIdentifier && $0.matches(app) }) else { return }
                entry.app = nil
                self.clean(entry)
                self.retry(entry, stableBeforeExit: ProcessInfo.processInfo.systemUptime - entry.readyAt > 5)
            }
        ]
    }

    private func select(_ entry: Entry, ifFront app: NSRunningApplication) {
        guard entries[entry.id] === entry, let child = entry.app, !child.isTerminated,
              child.processIdentifier == app.processIdentifier, lastSelected != app.processIdentifier,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == child.processIdentifier, entry.matches(front) else { return }
        lastSelected = front.processIdentifier
        onSelect(entry.id)
    }

    private func create(id: UUID, members: [String], apps: [NSRunningApplication], attempt: Int) {
        let entry = Entry(id: id, members: members, root: root, attempt: attempt)
        entries[id] = entry
        guard let executable = Bundle.main.url(forResource: "TrifoldGroupEntry", withExtension: nil) else {
            os_log("Group entry helper is missing", log: log, type: .error)
            entry.retryAfter = ProcessInfo.processInfo.systemUptime + 30
            return
        }
        let icons = apps.prefix(3).compactMap(Self.icon)
        if let image = try? Self.renderIcon(icons, size: 192) {
            entry.switcherIcon = NSImage(cgImage: image, size: NSSize(width: 96, height: 96))
        }
        builder.async { [self] in
            do {
                try Self.build(entry, executable: executable, icons: icons)
                DispatchQueue.main.async { [self] in
                    guard entries[id] === entry else { clean(entry); return }
                    launch(entry)
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    os_log("Group entry build failed: %{public}@", log: log, type: .error, error.localizedDescription)
                    clean(entry)
                    retry(entry)
                }
            }
        }
    }

    private func launch(_ entry: Entry) {
        entry.launching = true
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.promptsUserIfNeeded = false
        config.createsNewApplicationInstance = true
        config.allowsRunningApplicationSubstitution = false
        config.arguments = ["--trifold-parent", String(getpid())]
        NSWorkspace.shared.openApplication(at: entry.bundle, configuration: config) { [self] app, error in
            DispatchQueue.main.async { [self] in
                entry.launching = false
                let pendingActivation = entry.pendingActivation
                entry.pendingActivation = nil
                guard let app, entry.matches(app), !app.isTerminated else {
                    os_log("Group entry launch failed: %{public}@", log: log, type: .error, error?.localizedDescription ?? "Unexpected application identity")
                    clean(entry)
                    retry(entry)
                    return
                }
                entry.app = app
                guard entries[entry.id] === entry else { retire(entry); return }
                entry.readyAt = ProcessInfo.processInfo.systemUptime
                if let pendingActivation, pendingActivation.processIdentifier == app.processIdentifier {
                    select(entry, ifFront: pendingActivation)
                }
                os_log("Native group entry ready: %{public}@ pid %d", log: log, type: .default, entry.identifier, app.processIdentifier)
            }
        }
    }

    private func retry(_ entry: Entry, stableBeforeExit: Bool = false) {
        guard entries[entry.id] === entry else { return }
        let next = stableBeforeExit ? 1 : entry.attempt + 1
        guard next <= 3 else {
            entry.retryAfter = ProcessInfo.processInfo.systemUptime + 30
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(next)) { [weak self] in
            guard let self, self.entries[entry.id] === entry, let apps = self.desired[entry.id] else { return }
            self.create(id: entry.id, members: entry.members, apps: apps, attempt: next)
        }
    }

    private func retire(_ entry: Entry) {
        // A retired build or launch cleans up in its own completion callback.
        guard let app = entry.app else { return }
        if !app.isTerminated, let live = NSRunningApplication(processIdentifier: app.processIdentifier),
           app.isEqual(live), entry.matches(live) { _ = kill(live.processIdentifier, SIGTERM) }
        // The mapped process has its executable open; removing this private
        // bundle also prevents Dock from relaunching a dissolved group.
        clean(entry)
    }

    private func clean(_ entry: Entry) {
        try? FileManager.default.removeItem(at: entry.directory)
        if entries.isEmpty { _ = rmdir(root.path) }
    }

    private static func build(_ entry: Entry, executable: URL, icons: [CGImage]) throws {
        let files = FileManager.default
        let root = entry.directory.deletingLastPathComponent()
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let contents = entry.bundle.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try files.createDirectory(at: macOS, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.createDirectory(at: resources, withIntermediateDirectories: true)
        try files.copyItem(at: executable, to: macOS.appendingPathComponent("TrifoldGroupEntry"))
        let plist: [String: Any] = [
            "CFBundleIdentifier": entry.identifier, "CFBundleName": "Trifold", "CFBundleDisplayName": "Trifold",
            "CFBundleExecutable": "TrifoldGroupEntry", "CFBundlePackageType": "APPL", "CFBundleIconFile": "Group.icns",
            "CFBundleInfoDictionaryVersion": "6.0", "CFBundleVersion": "1", "CFBundleShortVersionString": "1",
            "LSMinimumSystemVersion": "13.0", "LSUIElement": false, "NSHighResolutionCapable": true,
            "NSSupportsAutomaticTermination": false
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try writeIcon(icons, to: resources.appendingPathComponent("Group.icns"))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--timestamp=none", "--identifier", entry.identifier, entry.bundle.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { throw NSError(domain: "TrifoldGroupSignature", code: Int(sign.terminationStatus)) }
    }

    private static func icon(_ app: NSRunningApplication) -> CGImage? {
        if let url = app.bundleURL, let bundle = Bundle(url: url),
           let file = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
           let iconURL = bundle.url(forResource: (file as NSString).deletingPathExtension, withExtension: "icns"),
           let source = CGImageSourceCreateWithURL(iconURL as CFURL, nil) {
            let reps = (0..<CGImageSourceGetCount(source)).compactMap { i -> (Int, Int)? in
                guard let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [String: Any],
                      let pixels = props[kCGImagePropertyPixelWidth as String] as? Int else { return nil }
                return (i, abs(pixels - 256))
            }
            if let index = reps.min(by: { $0.1 < $1.1 })?.0,
               let image = CGImageSourceCreateImageAtIndex(source, index, nil) { return image }
        }
        let image = app.icon ?? app.bundleURL.map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSWorkspace.shared.icon(for: .applicationBundle)
        var rect = CGRect(x: 0, y: 0, width: 256, height: 256)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    private static func writeIcon(_ icons: [CGImage], to url: URL) throws {
        let sizes = [16, 32, 64, 128, 256, 512]
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.icns.identifier as CFString, sizes.count, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for size in sizes {
            let image = try renderIcon(icons, size: size)
            CGImageDestinationAddImage(destination, image, nil)
        }
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func renderIcon(_ icons: [CGImage], size: Int) throws -> CGImage {
        let color = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.fileWriteUnknown) }
        ctx.scaleBy(x: CGFloat(size) / 512, y: CGFloat(size) / 512)
        ctx.interpolationQuality = .high
        let plate = CGPath(roundedRect: CGRect(x: 42, y: 42, width: 428, height: 428), cornerWidth: 94, cornerHeight: 94, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -5), blur: 8, color: CGColor(gray: 0, alpha: 0.30))
        ctx.setFillColor(CGColor(gray: 0.23, alpha: 1))
        ctx.addPath(plate)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(plate)
        ctx.clip()
        if let gradient = CGGradient(colorsSpace: color, colors: [
            CGColor(srgbRed: 0.38, green: 0.40, blue: 0.44, alpha: 1),
            CGColor(srgbRed: 0.19, green: 0.20, blue: 0.23, alpha: 1)] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 200, y: 470), end: CGPoint(x: 310, y: 42), options: [])
        }
        ctx.restoreGState()
        let centers: [CGPoint], side: CGFloat
        switch icons.count {
        case 3: centers = [CGPoint(x: 256, y: 344), CGPoint(x: 166, y: 188), CGPoint(x: 346, y: 188)]; side = 205
        case 2: centers = [CGPoint(x: 193, y: 305), CGPoint(x: 319, y: 207)]; side = 241
        default: centers = [CGPoint(x: 256, y: 256)]; side = 304
        }
        for (icon, center) in zip(icons, centers) {
            ctx.draw(icon, in: CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side))
        }
        guard let image = ctx.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        return image
    }

    deinit { stop() }
}
