import AppKit

/// The window every test draws in. macOS moves a window with a title bar back
/// onto the display when it is shown, wherever it was placed, so the test pages
/// covered the screen of whoever was using the Mac. This one stays where it is
/// put and, should macOS move it anyway, is clear and lets clicks through.
final class OffscreenWindow: NSWindow {
    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask,
                  backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backing, defer: flag)
        alphaValue = 0
        ignoresMouseEvents = true
        animationBehavior = .none
    }

    /// Pop-ups and sheets are windows of their own, which macOS puts on the
    /// display and fades in.
    private var openedAlphas: [NSKeyValueObservation] = []
    private func hide(_ opened: NSWindow) {
        opened.alphaValue = 0
        opened.ignoresMouseEvents = true
        opened.animationBehavior = .none
        openedAlphas.append(opened.observe(\.alphaValue) { opened, _ in
            MainActor.assumeIsolated { if opened.alphaValue != 0 { opened.alphaValue = 0 } }
        })
    }

    override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) {
        hide(childWin)
        super.addChildWindow(childWin, ordered: place)
    }

    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        hide(sheetWindow)
        super.beginSheet(sheetWindow, completionHandler: handler)
        sheetWindow.alphaValue = 0
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
