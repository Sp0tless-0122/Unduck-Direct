import CoreAudio
import SwiftUI
import AppKit
import DuckAudioCore

/// Unduck Direct is menu-bar only: every piece of its UI lives in the custom
/// panel owned by `StatusBarController`, so it runs on a plain AppKit entry
/// point instead of the SwiftUI `App` lifecycle.
///
/// It used to declare `Settings { EmptyView() }` purely to satisfy SwiftUI's
/// rule that an `App` must have at least one scene. macOS opened that scene on
/// launch, so an empty "Unduck Direct Settings" window appeared every time and had
/// to be closed by hand. With no scene graph there is no window for the system
/// to open or restore.
@main
@MainActor
enum DuckAudioMain {
    /// `NSApplication` holds its delegate weakly, so it is retained here.
    private static var appDelegate: DuckAudioAppDelegate?

    static func main() {


        let application = NSApplication.shared
        let delegate = DuckAudioAppDelegate()
        appDelegate = delegate
        application.delegate = delegate
        application.run()
    }

}
// MARK: - Menu-bar glyph (template NSImage — same duck primitives)

enum MenuBarGlyph {
    static let image: NSImage = make()

    static func make(tint: NSColor? = nil) -> NSImage {
        let unit: CGFloat = 24
        let target: CGFloat = 18
        let img = NSImage(size: NSSize(width: target, height: target), flipped: true) { _ in
            let s = target / unit
            func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
                NSRect(x: x * s, y: y * s, width: w * s, height: h * s)
            }
            (tint ?? NSColor.black).setFill()
            // body
            NSBezierPath(ovalIn: r(10 - 7.7, 14.6 - 5.3, 15.4, 10.6)).fill()
            // head
            NSBezierPath(ovalIn: r(14.3 - 4.7, 9 - 4.7, 9.4, 9.4)).fill()
            // bill (7° tilt is imperceptible at this size → drawn flat)
            NSBezierPath(roundedRect: r(16.3, 7.7, 6.6, 3.1), xRadius: 1.55 * s, yRadius: 1.55 * s).fill()
            return true
        }
        img.isTemplate = tint == nil   // adapts to light/dark menu bars
        return img
    }
}

