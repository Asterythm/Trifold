import AppKit
import QuartzCore
import CoreImage
import UniformTypeIdentifiers

private final class SwitcherPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct SwitcherItem {
    enum ID: Hashable { case pane(Int, pid_t), task(SwitchTarget) }
    let id: ID
    let app: NSRunningApplication
    var groupIcon: NSImage? = nil
    var groupTitle: String? = nil

    var title: String {
        if case .task(.group) = id {
            if let groupTitle, !groupTitle.isEmpty { return groupTitle }
            return "Trifold"
        }
        return app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? L10n.t("App", zh: "应用")
    }
}

/// Measurements in AppKit points, calibrated against the 2x system switcher.
private struct SwitcherLayout {
    static let pitch: CGFloat = 134
    static let height: CGFloat = 176
    static let horizontalPadding: CGFloat = 21
    static let cornerRadius: CGFloat = 60
    let count: Int
    let size: CGSize

    init(items: Int, available: CGSize) {
        let width = max(1, available.width - 32)
        let usableHeight = max(1, available.height - 16)
        // Fit all icons while they remain legible, then scroll the row.
        let minimumPitch: CGFloat = 54
        count = min(items, max(1, Int((width - 2 * Self.horizontalPadding) / minimumPitch)))
        let baseWidth = Self.pitch * CGFloat(count) + 2 * Self.horizontalPadding
        let scale = min(1, width / baseWidth, usableHeight / Self.height)
        size = CGSize(width: floor(baseWidth * scale), height: min(usableHeight, max(96, floor(Self.height * scale))))
    }
}

private final class SwitcherTile: NSView {
    private let icon: NSImageView
    private let plate = NSView()
    var selected = false {
        didSet {
            plate.isHidden = !selected
            setAccessibilitySelected(selected)
        }
    }

    init(item: SwitcherItem) {
        let app = item.app
        let image = item.groupIcon ?? app.icon ?? app.bundleURL.map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSWorkspace.shared.icon(for: .applicationBundle)
        icon = NSImageView(image: image)
        icon.imageScaling = .scaleProportionallyUpOrDown
        super.init(frame: .zero)
        plate.wantsLayer = true
        plate.layer?.cornerCurve = .continuous
        plate.isHidden = true
        plate.setAccessibilityElement(false)
        addSubview(plate)
        icon.setAccessibilityElement(false)
        addSubview(icon)
        setAccessibilityElement(true)
        setAccessibilityRole(.row)
        setAccessibilityLabel(item.title)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let scale = min(bounds.width / SwitcherLayout.pitch, bounds.height / SwitcherLayout.height)
        func centeredSquare(_ side: CGFloat) -> CGRect {
            let w = round(side * scale)
            return CGRect(x: round((bounds.width - w) / 2), y: round((bounds.height - w) / 2), width: w, height: w)
        }
        // A standard 128-point app icon contains 104 points of visible artwork.
        icon.frame = centeredSquare(128)
        plate.frame = centeredSquare(120)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        plate.layer?.cornerRadius = 31 * scale
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let hairline = 1 / (window?.backingScaleFactor ?? 1)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let color = dark ? NSColor.white : NSColor.black
            plate.layer?.backgroundColor = color.withAlphaComponent(contrast ? 0.50 : (dark ? 0.28 : 0.14)).cgColor
            plate.layer?.borderWidth = hairline
            plate.layer?.borderColor = color.withAlphaComponent(contrast ? 0.70 : (dark ? 0.28 : 0.18)).cgColor
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }
}

/// Refract the composited glass underneath this view. Icons are drawn by a
/// sibling above it. The neutral centre leaves the backdrop at its native scale.
private final class GlassRim: NSView {
    private var mapSize: CGSize = .zero

    func update(for size: CGSize) {
        guard size != mapSize, size.width > 0, size.height > 0 else { return }
        mapSize = size
        wantsLayer = true
        let bezelRadius = SwitcherLayout.cornerRadius * size.height / SwitcherLayout.height
        layer?.cornerRadius = bezelRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        let w = Int(ceil(size.width)), h = Int(ceil(size.height))
        let radius = min(bezelRadius, min(size.width, size.height) / 2)
        let band = min(14, radius)
        var map = [UInt8](repeating: 128, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let offset = (y * w + x) * 4
                map[offset + 3] = 255
                let px = CGFloat(x) + 0.5 - size.width / 2
                let py = CGFloat(y) + 0.5 - size.height / 2
                let dx = abs(px) - (size.width / 2 - radius)
                let dy = abs(py) - (size.height / 2 - radius)
                let ex = max(dx, 0), ey = max(dy, 0)
                let length = hypot(ex, ey)
                let depth = radius - length - min(max(dx, dy), 0)
                guard depth >= 0, depth < band else { continue }
                let nx = length > 0 ? ex / length : (dx >= dy ? 1.0 : 0.0)
                let ny = length > 0 ? ey / length : (dx < dy ? 1.0 : 0.0)
                let falloff = 1 - depth / band
                let bend = 126 * falloff * falloff
                map[offset] = UInt8((128 + (px < 0 ? -nx : nx) * bend).rounded())
                map[offset + 1] = UInt8((128 + (py < 0 ? -ny : ny) * bend).rounded())
            }
        }
        let field = CIImage(bitmapData: Data(map), bytesPerRow: w * 4,
                            size: CGSize(width: w, height: h), format: .RGBA8, colorSpace: nil)
        guard let lens = CIFilter(name: "CIDisplacementDistortion") else { return }
        lens.setValue(field, forKey: "inputDisplacementImage")
        lens.setValue(24, forKey: kCIInputScaleKey)
        backgroundFilters = [lens]
    }
}

private final class SwitcherIconRow: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let bezelRadius = SwitcherLayout.cornerRadius * bounds.height / SwitcherLayout.height
        let line = 1 / (window?.backingScaleFactor ?? 1)
        let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: line / 2, dy: line / 2),
                                xRadius: bezelRadius - line / 2, yRadius: bezelRadius - line / 2)
        NSColor.white.withAlphaComponent(0.20).setStroke()
        edge.lineWidth = line
        edge.stroke()
    }
}

private final class SwitcherBezel: NSView {
    override var isOpaque: Bool { false }

    private let iconRow = SwitcherIconRow()
    private let caption = NSTextField(labelWithString: "")
    private let surface: NSView
    private let rim = GlassRim()
    private var owners: [SwitcherItem.ID] = []
    private var tiles: [SwitcherTile] = []

    override init(frame: NSRect) {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .clear
            glass.cornerRadius = SwitcherLayout.cornerRadius
            glass.contentView = NSView()
            surface = glass
        } else {
            let blur = NSVisualEffectView()
            blur.material = .underWindowBackground
            blur.blendingMode = .behindWindow
            blur.state = .active
            surface = blur
        }
        super.init(frame: frame)
        sizeSurface()
        addSubview(surface)
        rim.setAccessibilityElement(false)
        addSubview(rim)
        addSubview(iconRow)
        caption.alignment = .center
        caption.lineBreakMode = .byTruncatingMiddle
        caption.maximumNumberOfLines = 1
        caption.textColor = .labelColor
        caption.setAccessibilityElement(false)
        addSubview(caption)
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel(L10n.t("App Switcher", zh: "应用切换器"))
    }

    required init?(coder: NSCoder) { nil }

    private func sizeSurface() {
        guard surface.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bezelRadius = SwitcherLayout.cornerRadius * bounds.height / SwitcherLayout.height
        if #available(macOS 26.0, *), let glass = surface as? NSGlassEffectView {
            glass.cornerRadius = bezelRadius
        } else if let blur = surface as? NSVisualEffectView {
            blur.maskImage = NSImage(size: bounds.size, flipped: false) { rect in
                NSColor.white.setFill()
                NSBezierPath(roundedRect: rect, xRadius: bezelRadius, yRadius: bezelRadius).fill()
                return true
            }
        }
        surface.frame = bounds
        rim.frame = bounds
        rim.update(for: bounds.size)
        iconRow.frame = CGRect(origin: .zero, size: bounds.size)
        CATransaction.commit()
    }

    func display(_ items: [SwitcherItem], selected index: Int) {
        // Mix a small amount of the sharp backdrop into the native glass.
        // Keep icons and the refractive rim at full opacity.
        surface.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0.92
        let keys = items.map(\.id)
        if keys != owners {
            let previous = Dictionary(zip(owners, tiles), uniquingKeysWith: { first, _ in first })
            tiles.forEach { $0.removeFromSuperview() }
            tiles = items.map { previous[$0.id] ?? SwitcherTile(item: $0) }
            tiles.forEach { iconRow.addSubview($0) }
            owners = keys
            setAccessibilityChildren(tiles)
        }
        for (i, tile) in tiles.enumerated() where tile.selected != (i == index) { tile.selected = i == index }
        caption.stringValue = items[index].title
        setAccessibilitySelectedChildren([tiles[index]])
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func item(at point: CGPoint) -> SwitcherItem.ID? {
        let local = iconRow.convert(point, from: nil)
        return zip(owners, tiles).first { $1.frame.contains(local) }?.0
    }

    override func layout() {
        super.layout()
        sizeSurface()
        guard !tiles.isEmpty else { return }
        let baseWidth = 2 * SwitcherLayout.horizontalPadding + CGFloat(tiles.count) * SwitcherLayout.pitch
        let scale = min(1, bounds.width / baseWidth, bounds.height / SwitcherLayout.height)
        let inset = SwitcherLayout.horizontalPadding * scale
        let width = (bounds.width - 2 * inset) / CGFloat(tiles.count)
        for (i, tile) in tiles.enumerated() {
            tile.frame = CGRect(x: inset + CGFloat(i) * width, y: 0, width: width, height: bounds.height)
        }
        guard let selected = tiles.first(where: { $0.selected }) else { return }
        caption.font = .systemFont(ofSize: max(11, 13 * scale), weight: .bold)
        let textSize = caption.intrinsicContentSize
        let margin = max(4, floor(14 * scale))
        let textWidth = (caption.stringValue as NSString).size(withAttributes: [.font: caption.font!]).width
        let length = min(ceil(max(textWidth, textSize.width)) + 12, bounds.width - 2 * margin)
        let left = min(max(margin, floor(selected.frame.midX - length / 2)), bounds.width - length - margin)
        let bottom = max(1, floor(bounds.midY - 60 * scale - 4 * scale - textSize.height))
        caption.frame = CGRect(x: left, y: bottom, width: length, height: textSize.height)
    }
}

/// Shows the live panes of the focused group while Option is held.
final class WorkspaceSwitcherHUD: NSObject {
    private var panel: SwitcherPanel?
    private var bezel: SwitcherBezel?
    private var firstVisible = 0
    private var displayID: CGDirectDisplayID?
    private var reveal: Timer?
    private var pending: (items: [SwitcherItem], selected: Int)?

    override init() {
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(desktopChanged(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(desktopChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func show(items: [SwitcherItem], selected: Int, on screen: NSScreen) {
        guard items.indices.contains(selected), let id = Self.id(of: screen) else { hide(); return }
        if displayID != id { discardPanel(); displayID = id }
        if panel?.isVisible == true {
            present(items: items, selected: selected, on: screen)
            return
        }
        if let previous = pending {
            pending = (items, selected)
            if previous.items[previous.selected].id == items[selected].id { return }
            cancelReveal()
            present(items: items, selected: selected, on: screen)
            return
        }
        pending = (items, selected)
        // Resolve the real application icons while the initial debounce runs.
        present(items: items, selected: selected, on: screen, orderFront: false)
        guard pending != nil else { return }
        let timer = Timer(timeInterval: 0.12, repeats: false) { [weak self] _ in
            guard let self, self.displayID == id, let request = self.pending else { return }
            self.cancelReveal()
            guard let current = NSScreen.screens.first(where: { Self.id(of: $0) == id }) else { return }
            self.present(items: request.items, selected: request.selected, on: current)
        }
        reveal = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func item(atQuartzPoint point: CGPoint) -> SwitcherItem.ID? {
        guard let panel, panel.isVisible, let top = NSScreen.screens.first?.frame.maxY else { return nil }
        let local = panel.convertPoint(fromScreen: CGPoint(x: point.x, y: top - point.y))
        return bezel?.item(at: local)
    }

    func hide() {
        cancelReveal()
        panel?.orderOut(nil)
        firstVisible = 0
    }

    private func cancelReveal() {
        reveal?.invalidate()
        reveal = nil
        pending = nil
    }

    private static func id(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private func present(items: [SwitcherItem], selected: Int, on screen: NSScreen, orderFront: Bool = true) {
        let area = screen.frame
        let layout = SwitcherLayout(items: items.count, available: screen.visibleFrame.size)
        let count = layout.count
        let first = min(max(0, min(selected, max(firstVisible, selected - count + 1))), items.count - count)
        firstVisible = first
        let visible = Array(items[first..<(first + count)])
        let size = layout.size
        let frame = CGRect(x: floor(area.midX - size.width / 2), y: floor(area.midY - size.height / 2),
                           width: size.width, height: size.height)
        if panel == nil {
            let window = SwitcherPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.hidesOnDeactivate = false
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior = [.transient, .ignoresCycle]
            window.level = .modalPanel
            window.animationBehavior = .none
            window.setAccessibilityTitle(L10n.t("App Switcher", zh: "应用切换器"))
            let content = SwitcherBezel(frame: CGRect(origin: .zero, size: size))
            window.contentView = content
            bezel = content
            panel = window
        }
        guard let panel, let bezel else { return }
        if panel.frame != frame { panel.setFrame(frame, display: false, animate: false) }
        bezel.display(visible, selected: selected - first)
        guard orderFront, !panel.isVisible else { return }
        panel.display()
        CATransaction.flush()
        panel.orderFrontRegardless()
    }

    @objc private func desktopChanged(_ notification: Notification) { discardPanel() }

    private func discardPanel() {
        hide()
        panel = nil
        bezel = nil
        displayID = nil
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        hide()
    }
}
