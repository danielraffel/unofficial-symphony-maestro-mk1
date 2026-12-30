import AppKit
import Testing
@testable import MaestroApp

@MainActor
@Suite(.serialized) struct ToolbarItemsUnborderedTests {
    final class Delegate: NSObject, NSToolbarDelegate {
        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.toggleSidebar] }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.toggleSidebar] }
        func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                     willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? { nil }
    }

    private func sidebarItem(_ toolbar: NSToolbar) -> NSToolbarItem? {
        toolbar.items.first { $0.itemIdentifier == .toggleSidebar }
    }

    private func makeToolbar(_ delegate: Delegate) -> (NSToolbar, NSWindow) {
        let toolbar = NSToolbar(identifier: "test-unbordered-\(UUID().uuidString)")
        toolbar.delegate = delegate
        let window = OffscreenWindow(contentRect: NSRect(x: -5000, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.toolbar = toolbar
        return (toolbar, window)
    }

    /// The system sidebar button ignores `isBordered = false` on the item, which
    /// is why it kept its glass circle; `unborder` reaches its button.
    @Test func sidebarButtonIgnoresItemSetterButUnborderWorks() {
        let delegate = Delegate()
        let (toolbar, window) = makeToolbar(delegate)
        defer { window.toolbar = nil }
        let item = sidebarItem(toolbar)
        #expect(item?.isBordered == true)
        item?.isBordered = false
        #expect(item?.isBordered == true)  // the item's own setter has no effect
        if let item { ToolbarItemsUnbordered.unborder(item) }
        #expect(item?.isBordered == false)
    }

    /// Unbordered as it is added, before it is drawn, so no circle at launch.
    @Test func sidebarButtonIsUnborderedWhenAdded() {
        ToolbarItemsUnbordered.install()
        defer { ToolbarItemsUnbordered.uninstall() }
        let delegate = Delegate()
        let (toolbar, window) = makeToolbar(delegate)
        defer { window.toolbar = nil }
        #expect(sidebarItem(toolbar)?.isBordered == false)
    }
}
