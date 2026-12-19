import SwiftUI

/// Shared preference-aware help text for Maestro controls.
struct MaestroHelpModifier: ViewModifier {
    static let preferenceKey = "showTooltips"

    @AppStorage("showTooltips") private var showTooltips = true

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: preferenceKey) as? Bool ?? true
    }

    let text: String

    // With tooltips off, or no text, the control has no help at all. An empty
    // help string may still leave a tooltip region, and a view appearing under the
    // pointer (a knob's type-in field after a double-click) could flash an
    // empty tooltip. Switching the preference redraws the controls once.
    func body(content: Content) -> some View {
        if showTooltips, !text.isEmpty {
            content.help(text)
        } else {
            content
        }
    }
}

extension View {
    /// Shows the control's help text when tooltips are enabled in Preferences.
    func maestroHelp(_ text: String) -> some View {
        modifier(MaestroHelpModifier(text: text))
    }
}
