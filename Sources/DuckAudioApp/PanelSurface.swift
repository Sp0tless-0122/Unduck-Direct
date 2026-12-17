import AppKit

/// Keep the compositor's rectangular window outside the visible card. The
/// glass, fallback blur and hosted view share the same continuous clip.
@MainActor
final class PanelSurface: NSView {
    static let margin: CGFloat = 10
    static let radius: CGFloat = 31
    private let clip = NSView()
    private let material: NSView

    override var isOpaque: Bool { false }

    init(content: NSView) {
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = Self.radius
            glass.contentView = content
            material = glass
        } else {
            let blur = NSVisualEffectView()
            blur.material = .popover
            blur.blendingMode = .behindWindow
            blur.state = .active
            content.frame = blur.bounds
            blur.addSubview(content)
            material = blur
        }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        clip.wantsLayer = true
        clip.layer?.cornerRadius = Self.radius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        clip.addSubview(material)
        addSubview(clip)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let inset = Self.margin
        guard bounds.width > 2 * inset, bounds.height > 2 * inset else { return }
        // Avoid an independently animated mask lagging behind a resizing window.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clip.frame = bounds.insetBy(dx:inset,dy:inset)
        material.frame = clip.bounds
        CATransaction.commit()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(dirtyRect)
        let rect = clip.frame
        guard !rect.isEmpty else { return }
        let path = CGPath(roundedRect:rect,cornerWidth:Self.radius,cornerHeight:Self.radius,transform:nil)
        ctx.saveGState()
        ctx.addRect(bounds)
        ctx.addPath(path)
        ctx.clip(using:.evenOdd)
        ctx.setShadow(offset:CGSize(width:0,height:-1),blur:6,color:NSColor.black.withAlphaComponent(0.25).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }
}
