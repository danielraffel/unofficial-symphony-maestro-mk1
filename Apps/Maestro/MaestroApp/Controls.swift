import SwiftUI
import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import MaestroCore
import MaestroDevice


// MARK: - Feature Views

/// Preference key to measure analog strip height for aligning ADAT/DIGITAL sections.
struct AnalogStripHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// How tall a column in a rack row is.
enum RackHeight: Equatable {
    /// As its content.
    case natural
    /// Where the row has no open strip to follow.
    case fixed(CGFloat)
    /// As the strips in its row. The layout gives every column the same height
    /// at once, so they all move together when the strips grow or shrink; a
    /// measured height would reach the others a step later.
    case row
}

extension View {
    func rackHeight(_ height: RackHeight) -> some View {
        let fixed: CGFloat? = switch height {
        case .natural: nil
        case .fixed(let value): value
        case .row: 0
        }
        return frame(minHeight: fixed, idealHeight: fixed, maxHeight: height == .row ? .infinity : fixed, alignment: .top)
    }
}

extension Animation {
    /// For anything that changes the strips' height. Apply it to the whole
    /// rack, so strips, dividers, panels and corners move as one.
    static var stripHeight: Animation { .easeInOut(duration: stripHeightSeconds) }
    #if DEBUG
    /// A test slows it down to look at the steps.
    nonisolated(unsafe) static var stripHeightSeconds = 0.2
    #else
    static let stripHeightSeconds = 0.2
    #endif
}

#if DEBUG
/// Lets a test use the controls a page draws: menus and gestures cannot be
/// driven in one. Not in released builds.
@MainActor enum DrawnControls {
    enum Control { case menu([(String, () -> Void)]), toggle(() -> Void), level(Binding<Double>) }
    static var record: ((_ help: String, Control) -> Void)?
    static var readout: ((TrimStripID, LevelReadoutEntry<Int>) -> Void)?
    static var frame: ((String, CGRect) -> Void)?
    static var settings: ((ControlOnlyPage) -> Void)?
    static var waiting: ((DeviceUnit, String) -> Void)?
    static var tab: ((@escaping (Bool) -> Void) -> Void)?
}
#endif

/// Dropdown pill with bordered container, hover chevron, and tooltip.
/// Uses Button(.plain) + native NSMenu — guarantees FULL-AREA click targets.
/// On macOS, Menu(.borderlessButton) only hits text content, not backgrounds.
/// Button(.plain) hits all visible content inside its label (same fix as toggleButton).
/// On hover: background lightens, border strengthens, chevron appears at end.
struct PillMenu: View {
    let text: String
    var highlight: Bool = false
    var highlightColor: Color = .purple
    var fontSize: CGFloat = 8
    var pillHeight: CGFloat = 18
    var toolTip: String = ""
    let options: [(String, () -> Void)]
    @State private var isHovered = false

    var body: some View {
        #if DEBUG
        let _ = DrawnControls.record?(toolTip, .menu(options))
        #endif
        Button {
            showNativeMenu()
        } label: {
            // Background INSIDE label — full-area hit testing on macOS.
            // Button(.plain) only hits visible content; background inside
            // the label counts as visible content and expands the click area.
            // ZStack: text is perfectly centered independent of the chevron,
            // which floats at the trailing edge and only appears on hover.
            ZStack {
                Text(text)
                    .font(.system(size: fontSize, weight: .medium))
                    .lineLimit(1)

                HStack {
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: max(6, fontSize - 1), weight: .medium))
                        .opacity(isHovered ? 0.5 : 0)
                        .padding(.trailing, 3)
                }
            }
            .foregroundStyle(highlight ? highlightColor : .primary)
            .frame(maxWidth: .infinity)
            .frame(height: pillHeight)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isHovered ? RackPalette.wellHover : RackPalette.well)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(highlight ? highlightColor.opacity(isHovered ? 0.22 : 0.15) : .clear)
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(highlight
                        ? highlightColor.opacity(isHovered ? 0.6 : 0.5)
                        : RackPalette.wellEdge.opacity(isHovered ? 1 : 0.6), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .maestroHelp(toolTip)
    }

    private func showNativeMenu() {
        // A native menu should also commit and dismiss any active TextField
        // edit elsewhere in the mixer. Without this, the old label keeps its
        // insertion/selection highlight while the menu is open.
        NSApp.keyWindow?.endEditing(for: nil)
        NSApp.keyWindow?.makeFirstResponder(nil)
        let menu = NSMenu()
        for (label, action) in options {
            let item = NSMenuItem(title: label, action: #selector(PillMenuTarget.fire), keyEquivalent: "")
            let target = PillMenuTarget(action)
            item.target = target
            item.representedObject = target  // prevent ARC dealloc during menu display
            // Show checkmark next to the currently selected item
            if label == text {
                item.state = .on
            }
            menu.addItem(item)
        }
        // popUp is synchronous — blocks until menu dismissed, then actions fire
        if let event = NSApp.currentEvent, let contentView = event.window?.contentView {
            let point = contentView.convert(event.locationInWindow, from: nil)
            menu.popUp(positioning: nil, at: point, in: contentView)
        }
    }
}

/// Target-action bridge for NSMenuItem → Swift closure.
private class PillMenuTarget: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}

// MARK: - Custom Controls

/// Rotary knob control inspired by Logic Pro's pan/send knobs.
/// 270° arc indicator, vertical-drag interaction, Shift for fine mode,
/// double-click value label to type a number.
///
/// Evidence: `og_source/maestro2/App/Views/APRotaryKnobControl.m` — 270° arc, blue fill
/// Face colours for the knob body and fader thumb.
///
/// These are deliberately NOT `Color(.controlColor)` / `Color(.controlBackgroundColor)`.
/// Those are AppKit *dynamic* colours: they carry both appearances and pick one
/// by resolving against `NSAppearance.current` at the moment they are asked for a
/// concrete value. A plain `.fill(Color(.controlColor))` is fine, because SwiftUI
/// resolves it against the view's environment. Inside a `Gradient` it is not --
/// gradient stops are flattened to concrete colours when the gradient is built,
/// and if that happens on a path where `NSAppearance.current` is not the window's
/// appearance, the stop freezes to the wrong appearance's value.
/// `NSColor.controlColor` in dark mode is very nearly black, which is exactly the
/// reported symptom: black knob faces in a light-mode window, intermittently,
/// while every other colour stayed correct -- the arc, track and pointer are
/// SwiftUI-native and resolve normally.
///
/// Driving the stops from `@Environment(\.colorScheme)` keeps them inside the
/// SwiftUI colour pipeline, where they re-resolve with the view.
enum ControlFace {
    /// Which appearance these faces should actually be drawn for.
    ///
    /// `@Environment(\.colorScheme)` is the normal source and is correct for
    /// ordinary view content. It is NOT reliable for the knobs in
    /// `MonitorToolbarView`, which SwiftUI hosts in the window's `NSToolbar`
    /// rather than in the detail pane's view tree. Those knobs have twice been
    /// reported drawing their dark-mode face in a light-mode window
    /// (2026-09-11, 2026-09-14), and the pointer -- which came from
    /// `Color.primary` -- inverted along with it. Two independent colours
    /// flipping together is only possible if that subtree resolved
    /// `colorScheme` as `.dark`, so the environment value itself is what goes
    /// wrong, not the gradient flattening that `7ceef18` fixed.
    ///
    /// The state is intermittent: it did not reproduce here across window
    /// activation, backgrounding, or a full system light -> dark -> light round
    /// trip, so it cannot be fixed by chasing the trigger.
    ///
    /// `NSApp.effectiveAppearance` is the authoritative value and does not
    /// depend on where a view is hosted. In the normal case it agrees with the
    /// environment and nothing changes; when the environment is wrong, this is
    /// still right. The environment value is still passed in and used as the
    /// fallback for the one case AppKit cannot answer (no `NSApp` yet, e.g. in
    /// a preview or a unit test).
    @MainActor
    static func resolve(_ environmentScheme: ColorScheme, appearance: AppAppearance) -> ColorScheme {
        // Read the explicit choice before AppKit: SwiftUI may update this subtree
        // before ContentView has applied the matching NSApp appearance.
        if let selectedScheme = appearance.colorScheme { return selectedScheme }
        guard let app = NSApp else { return environmentScheme }
        return app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? .dark
            : .light
    }

    /// Posted by the system when the user switches light/dark. Views that cache
    /// a resolved scheme re-resolve on this, because a stale environment may
    /// not re-render them on its own.
    static var appearanceChanged: NotificationCenter.Publisher {
        DistributedNotificationCenter.default().publisher(
            for: Notification.Name("AppleInterfaceThemeChangedNotification"))
    }

    /// Pointer/indicator colour for a knob face.
    ///
    /// Deliberately derived from the same scheme as the face rather than from
    /// `Color.primary`, so the pointer can never end up the same tone as the
    /// face it is drawn on -- it stays legible even if the scheme is wrong.
    /// The knob face is a light grey in both modes (`RackPalette`), so the
    /// pointer is dark in both.
    static func pointer(_ scheme: ColorScheme) -> Color {
        Color.black.opacity(scheme == .dark ? 0.8 : 0.75)
    }

    static func knobBody(_ scheme: ColorScheme) -> [Color] {
        // Nearly flat, as in current mixers: a light face, no heavy shading.
        scheme == .dark
            ? [Color(white: 0.62), Color(white: 0.55)]
            : [Color(white: 0.95), Color(white: 0.89)]
    }

    /// Fader cap: lit from above, a little lighter than the strip in both modes.
    static func faderThumb(_ scheme: ColorScheme) -> [Color] {
        scheme == .dark
            ? [Color(white: 0.56), Color(white: 0.40), Color(white: 0.34)]
            : [Color(white: 0.99), Color(white: 0.88), Color(white: 0.80)]
    }

    /// The line across the fader cap.
    static func faderLine(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.55) : Color.black.opacity(0.35)
    }
}

// MARK: - Readout type

/// The readouts' type: the system face with equal-width digits, as current
/// mixers use, in place of a small monospaced face whose slashed zero and grey
/// read as dated (owner, 2026-12-17, after Logic).
enum ReadoutType {
    static let value = Font.system(size: 11).monospacedDigit()
    static let meter = Font.system(size: 10).monospacedDigit()
    /// The dB numbers on meter and fader scales: the same face, so a 0 on a
    /// scale matches the 0 in the readout below it (owner, 2026-12-18).
    static func scale(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        Font.system(size: size, weight: weight).monospacedDigit()
    }
}

// MARK: - Rack palette

/// One set of colours for the channel strips and the page behind them, with
/// a dark and a light value for each role, made the same way in both modes:
/// strips lighter than the page, controls (level boxes, names, Mute/Solo, menus)
/// set into the strip as darker wells, and unlit meter segments a quiet neutral
/// with a trace of their zone colour (owner, 2026-12-17: "make them feel good
/// across light/dark", after Logic's dark mixer and Ableton Live's light theme).
/// Mute stays red and Solo yellow in both modes. Dynamic colours, so plain
/// fills follow the view's appearance; gradients use `ControlFace`.
enum RackPalette {
    // One grey ramp per mode, every surface a step on it (owner, 2026-12-17:
    // design the window as a whole, chrome included, so nothing competes).
    // Dark follows Logic, light Ableton Live's light theme. The frame (toolbar,
    // sidebar, status bar, the panels between strip groups) always sits between
    // the page and the strips, so it reads as one surround in both modes.
    //
    //            dark      light
    //  deepest   141415    B4B4B4   knob and fader tracks (meter unlit C9C9C9 in light)
    //  well      1C1C1E    C2C2C2   level boxes, names, menus
    //  page      1E1E1E    C8C8C8
    //  frame     262628    D1D1D1   toolbar, sidebar, status bar, panels
    //  strip     333335    DADADA
    static let page = dynamic(dark: 0x1E1E1E, light: 0xC8C8C8)
    /// The frame: toolbar, sidebar and status bar.
    static let band = dynamic(dark: 0x262628, light: 0xD1D1D1)
    /// The status bar: a half step from the frame toward the page, so it
    /// reads as its own bar under the toolbar (owner, 2026-12-17).
    static let statusBar = dynamic(dark: 0x222224, light: 0xCCCCCC)
    /// The Speaker/Headphone and Digital panel between the strip groups: the
    /// frame colour, so it does not read as another strip.
    static let controlPanel = band
    /// Lines inside that panel.
    static let panelDivider = dynamic(dark: 0x333335, light: 0xC2C2C2)
    static let strip = dynamic(dark: 0x333335, light: 0xDADADA)
    static let divider = dynamic(dark: 0x28282A, light: 0xC2C2C2)
    /// Outline round the sections between strips, which sit on the page.
    static let outline = dynamic(dark: 0x3A3A3D, light: 0xB4B4B4)
    static let well = dynamic(dark: 0x1C1C1E, light: 0xC2C2C2)
    static let wellHover = dynamic(dark: 0x232326, light: 0xBABABA)
    static let wellEdge = dynamic(dark: 0x3A3A3D, light: 0xACACAC)
    /// Buttons (M, S, D, Σ) when off: a step above the well.
    static let button = dynamic(dark: 0x262628, light: 0xC6C6C6)
    /// Buttons when off on the frame (toolbar, Speaker/Headphone panel): a
    /// step lighter than the frame in dark, as Logic's toolbar, and darker in
    /// light. `button` there would be the frame's own colour in dark.
    static let frameButton = dynamic(dark: 0x38383B, light: 0xC2C2C2)
    /// An empty slot (under Master, a lane with no setting): an outline only.
    static let slotEdge = dynamic(dark: 0x2C2C2F, light: 0xBDBDBD)
    static let faderTrack = dynamic(dark: 0x151516, light: 0xB4B4B4)
    /// Routing grid: one stripe that runs straight across each row, labels a
    /// step stronger than the cells.
    static let gridRow = dynamic(dark: 0x2A2A2C, light: 0xDADADA)
    static let gridRowAlt = dynamic(dark: 0x313133, light: 0xD1D1D1)
    // In light the labels are a step lighter than their rows: one step
    // darker put the alternate label on the page colour, and the grid's
    // bottom edge vanished (owner, 2026-12-17).
    static let gridLabel = dynamic(dark: 0x313133, light: 0xE2E2E2)
    static let gridLabelAlt = dynamic(dark: 0x38383B, light: 0xD8D8D8)
    static let gridLine = dynamic(dark: 0x1E1E1E, light: 0xC2C2C2)
    /// The column headers sit on the page, where gridLine (the page's own
    /// colour in dark) cannot show: a line that stands off the page instead.
    static let gridHeaderLine = dynamic(dark: 0x38383B, light: 0xADADAD)
    static let gridHeader = dynamic(dark: 0x48484B, light: 0xB4B4B4)
    /// The ring a knob's value arc runs in.
    static let knobTrack = dynamic(dark: 0x151516, light: 0xB4B4B4)
    /// Unlit meter segments, with a trace of the zone. Dark: the deepest step.
    /// Light: a shade under the strip, so lit segments stand out by brightness
    /// as well as colour; at the deepest step they were nearly as dark as the
    /// lit green, and an idle meter read as a muddy column (owner, 2026-12-17).
    static let unlit = dynamic(dark: 0x141415, light: 0xC9C9C9)
    /// The routing grid's hover row and column: the Sum to Mono purple mixed
    /// into the row grey (35% dark, 30% light), a nod to Apogee's logo; a
    /// routed cell on it keeps its grey over this purple (owner, 2026-12-17).
    static let routeHover = dynamic(dark: 0x463660, light: 0xB9AACD)
    /// Buttons when on: Logic's deep fills with a white letter (owner,
    /// 2026-12-17, sampled from Logic: red C5212E, mustard A18200, orange
    /// C1650A, green 007E2E). Mute red, as people expect (the owner chose it
    /// over the original art's blue); Solo Logic's mustard; Dim Logic's
    /// orange; Sum to Mono a purple of the same depth. Knob rings share them.
    static let mute = Color(nsColor: rgb(0xC5212E))
    /// Light: a clearer amber than Logic's mustard, which looked olive on
    /// the light strips (owner, 2026-12-17, white letter kept).
    static let solo = dynamic(dark: 0xA18200, light: 0xD9A21B)
    static let dim = Color(nsColor: rgb(0xC1650A))
    static let sum = Color(nsColor: rgb(0x7445B8))
    /// Logic's red and green, for recording (diagnostics) and going ahead
    /// (Agree and Send).
    static let record = Color(nsColor: rgb(0xC5212E))
    static let go = Color(nsColor: rgb(0x007E2E))
    /// Text in those colours: a step lighter in dark so it reads on grey.
    static let recordText = dynamic(dark: 0xE5483A, light: 0xC5212E)
    static let goText = dynamic(dark: 0x3CC85A, light: 0x007E2E)
    static let warningText = dynamic(dark: 0xE8964A, light: 0xC05C00)
    /// A note to read (the diagnostics consent): solid, in Logic's mustard
    /// family, fill, edge and icon one hue (owner, 2026-12-17).
    static let noteFill = dynamic(dark: 0x3A3318, light: 0xF3E6B5)
    static let noteEdge = dynamic(dark: 0xA18200, light: 0xD4B12A)
    static let noteIcon = dynamic(dark: 0xE0B82E, light: 0x8A6D00)
    /// A level knob's ring when nothing is engaged: neutral, as the knobs in
    /// the chosen mockups. With Mute, Dim or Sum on, the ring takes that
    /// button's colour, so a colour on a ring always names a lit button
    /// (owner, 2026-12-17: blue meant both muted and normal).
    static let knobRing = dynamic(dark: 0x77777C, light: 0x5A5A5E)
    /// Scale numbers and other secondary text on the strips.
    static let scaleText = dynamic(dark: 0xA9A9AD, light: 0x4F4F4F)
    /// Lit meter zones. Light uses a step deeper of each, which holds up on
    /// a light grey where the dark set's bright yellow and green fade.
    static let meterClip = dynamic(dark: 0xE5483A, light: 0xDE3A2C)
    static let meterHot = dynamic(dark: 0xF0952E, light: 0xEB8420)
    static let meterWarm = dynamic(dark: 0xE8CF3A, light: 0xDDB923)
    static let meterNormal = dynamic(dark: 0x3CC85A, light: 0x2FB24C)

    /// Unlit segment for a zone: the unlit grey with 4% of the zone, in both
    /// modes (owner chose the quieter light trace, 2026-12-17).
    static func unlit(zone hex: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return mix(hex, into: dark ? 0x141415 : 0xC9C9C9, amount: 0.04)
        })
    }

    static func mix(_ a: UInt32, into b: UInt32, amount t: CGFloat) -> NSColor {
        func c(_ h: UInt32, _ shift: UInt32) -> CGFloat { CGFloat((h >> shift) & 0xFF) / 255 }
        return NSColor(srgbRed: c(b, 16) + (c(a, 16) - c(b, 16)) * t,
                       green: c(b, 8) + (c(a, 8) - c(b, 8)) * t,
                       blue: c(b, 0) + (c(a, 0) - c(b, 0)) * t, alpha: 1)
    }

    static func dynamic(dark: UInt32, light: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? rgb(dark) : rgb(light)
        })
    }

    static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// Keeps a view's cached face appearance in step with the real one.
///
/// Seeds on appear, re-resolves whenever the environment changes (the normal
/// path), and again on the system light/dark notification — that last one
/// matters because a stale environment may never change, and so would never
/// re-render the view on its own.
@MainActor
private struct ResolvedFaceScheme: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppAppearance.storageKey) private var appearance: AppAppearance = .auto
    @Binding var scheme: ColorScheme

    func body(content: Content) -> some View {
        content
            .onAppear { resolveScheme() }
            .onChange(of: colorScheme) { _, _ in resolveScheme() }
            .onChange(of: appearance) { _, _ in
                // Let the root clear NSApp.appearance when switching back to Auto.
                DispatchQueue.main.async { resolveScheme() }
            }
            .onReceive(ControlFace.appearanceChanged) { _ in
                // NSApp.effectiveAppearance is updated on the same runloop pass
                // that delivers this, so re-read after it rather than during.
                DispatchQueue.main.async { resolveScheme() }
            }
    }

    private func resolveScheme() {
        scheme = ControlFace.resolve(colorScheme, appearance: appearance)
    }
}

extension View {
    /// See `ControlFace.resolve` for why this exists.
    func resolvingFaceScheme(into scheme: Binding<ColorScheme>) -> some View {
        modifier(ResolvedFaceScheme(scheme: scheme))
    }
}

struct RotaryKnobView: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let label: String
    let unit: String
    var size: CGFloat = 44
    var defaultValue: Double? = nil
    var arcColor: Color = Color(red: 0.52, green: 0.69, blue: 0.98) // Legacy blue #85AFFB
    /// When true, arc draws from center outward (for pan/balance controls).
    var bipolar: Bool = false
    /// When true, the built-in value readout is hidden (managed externally by parent view).
    var externalReadout: Bool = false
    /// Text drawn inside the knob face in place of the pointer: the Mixer's
    /// pan value, sign included, as in Logic (owner, 2026-12-17).
    var faceText: String? = nil
    /// Double-click action replacing the reset to `defaultValue` (the Mixer's
    /// pan knob opens its value for typing instead).
    var onDoubleClick: (() -> Void)? = nil
    /// When true, the label starts at the knob's left edge and does not
    /// widen the column: labels of different lengths then start at the same
    /// place (the Output page's Speaker and Headphone knobs; owner, 2026-12-16).
    var leadingLabel: Bool = false
    /// When true and `label` is empty, no title line is reserved above the
    /// knob, so its circle centres in its frame (the toolbar knobs, which sat
    /// below the centre of the buttons beside them; owner, 2026-12-17).
    var omitsEmptyLabel: Bool = false
    /// Called only when the USER moves the knob (not on external binding updates).
    /// Use this instead of onChange(of: value) to avoid double-writes when the binding
    /// is updated externally (e.g. volume keys changing speakerLevel during a drag).
    var onUserChange: ((Double) -> Void)? = nil
    var onUserChangeWithOld: ((Double, Double) -> Void)? = nil
    /// Reports whether the user is actively dragging this control.
    var onDragStateChange: ((Bool) -> Void)? = nil
    /// Called with delta when Option+Drag (batch pan mode). Parent applies to all targets.
    var onBatchDrag: ((Double) -> Void)? = nil
    /// Called once at drag start when Option is held (for snapshotting start pans).
    var onBatchDragStart: (() -> Void)? = nil
    var onBatchDragEnd: (() -> Void)? = nil
    /// Called on Option+click. When set, overrides the default reset-to-defaultValue behavior.
    var onOptionClick: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    /// Appearance the knob face is drawn for. Resolved from AppKit rather than
    /// taken straight from the environment -- see `ControlFace.resolve`.
    @State private var faceScheme: ColorScheme = .light

    @State private var isDragging = false
    @State private var isEditing = false
    @State private var editText = ""
    @FocusState private var editFocused: Bool
    /// Tells the other knobs this one opened its field, so one is open at a time.
    @State private var editIdentity = UUID()
    @State private var editOpenedAt = Date.distantPast
    @State private var dragStartValue: Double = 0

    private var normalizedValue: Double {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return (value - range.lowerBound) / span
    }

    /// The angle (in degrees) corresponding to the current value on the 270° arc.
    /// -225° = 7 o'clock (min), -90° = 12 o'clock (center), +45° = 5 o'clock (max).
    private var valueAngle: Double {
        -225 + normalizedValue * 270
    }

    /// The center angle of the arc (12 o'clock) = -90°.
    private var centerAngle: Double { -90 }

    /// Flat ends on the track and value arcs, as Logic: a rounded end ran
    /// half the line width past 12 o'clock and past the value (owner,
    /// 2026-12-17).
    static let arcCap: CGLineCap = .butt

    var body: some View {
        #if DEBUG
        let _ = DrawnControls.record?("Knob " + label, .level($value))
        #endif
        VStack(alignment: leadingLabel ? .leading : .center, spacing: 2) {
            if !(omitsEmptyLabel && label.isEmpty) {
            Text(label)
                // A leading label is a section title (Speaker, Headphone 1),
                // set like "Digital" (`ControlPanelTitle`).
                .font(leadingLabel ? ControlPanelTitle.font : .system(size: 9, weight: .medium))
                .foregroundStyle(leadingLabel ? AnyShapeStyle(ControlPanelTitle.color) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: leadingLabel ? size : nil, alignment: .leading)
            }

            ZStack {
                // Background track (gray arc)
                ArcShape(startAngle: -225, endAngle: 45, lineWidth: 3)
                    .stroke(RackPalette.knobTrack, style: StrokeStyle(lineWidth: 3.5, lineCap: Self.arcCap))
                    .frame(width: size, height: size)

                // Value arc (colored)
                if bipolar {
                    // Bipolar: arc from center (12 o'clock) to current value
                    let arcStart = min(centerAngle, valueAngle)
                    let arcEnd = max(centerAngle, valueAngle)
                    if abs(valueAngle - centerAngle) > 0.5 {
                        ArcShape(
                            startAngle: arcStart,
                            endAngle: arcEnd,
                            lineWidth: 3
                        )
                        .stroke(arcColor, style: StrokeStyle(lineWidth: 3, lineCap: Self.arcCap))
                        .frame(width: size, height: size)
                    }
                } else {
                    // Unipolar: arc from min (7 o'clock) to current value
                    ArcShape(
                        startAngle: -225,
                        endAngle: valueAngle,
                        lineWidth: 3
                    )
                    .stroke(arcColor, style: StrokeStyle(lineWidth: 3, lineCap: Self.arcCap))
                    .frame(width: size, height: size)
                }

                // Centre mark (pan knobs only): a thin tick in the arc colour on
                // the track at 12 o'clock, shown only when centred, as in Logic.
                // Off centre the coloured arc already starts there.
                if bipolar, abs(valueAngle - centerAngle) <= 0.5 {
                    // 1 pt, flat, and as long as the track is thick, so it
                    // sits in the track as a notch (owner, 2026-12-17).
                    Rectangle()
                        .fill(arcColor)
                        .frame(width: 1, height: 3.5)
                        .offset(y: -(size / 2 - 1.5))
                }

                // Knob body — adaptive for light/dark mode
                Circle()
                    .fill(
                        RadialGradient(
                            colors: ControlFace.knobBody(faceScheme),
                            center: .topLeading,
                            startRadius: 0,
                            endRadius: size * 0.4
                        )
                    )
                    .frame(width: faceDiameter, height: faceDiameter)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)

                // Position indicator — a short pointer from the knob body toward
                // the current value. Driven by the same resolved scheme as the
                // face, so it always contrasts against it. Points straight up
                // at center.
                if let faceText {
                    // Sized so the widest value ("-64", "+63") fits inside the face.
                    Text(faceText)
                        .font(.system(size: faceDiameter * 0.34, weight: .semibold).monospacedDigit())
                        .foregroundStyle(ControlFace.pointer(faceScheme))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .frame(width: faceDiameter * 0.86)
                        .allowsHitTesting(false)
                    // A short tick at the face's edge still shows the
                    // position, as Logic keeps one when panned (owner,
                    // 2026-12-17).
                    Capsule()
                        .fill(ControlFace.pointer(faceScheme))
                        .frame(width: 1.5, height: faceDiameter * 0.14)
                        .offset(y: -(faceDiameter / 2 - faceDiameter * 0.1))
                        .rotationEffect(.degrees(-135 + normalizedValue * 270))
                        .allowsHitTesting(false)
                } else {
                    Capsule()
                        .fill(ControlFace.pointer(faceScheme))
                        .frame(width: 1.5, height: size * 0.17)
                        .offset(y: -(size * 0.2))
                        .rotationEffect(.degrees(-135 + normalizedValue * 270))
                }
            }
            // Without this the knob is hit-tested against its drawn pixels, so
            // the transparent gap between the arc and the knob face ignored
            // drags. See GenerousHitArea.
            .contentShape(GenerousHitArea(dx: 6, dy: 6))
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                            onDragStateChange?(true)
                            dragStartValue = value
                            // Snapshot batch start pans if Option held
                            if NSEvent.modifierFlags.contains(.option) {
                                onBatchDragStart?()
                            }
                        }
                        let sensitivity: Double = NSEvent.modifierFlags.contains(.shift) ? 0.25 : 1.0
                        let delta = -gesture.translation.height * sensitivity
                        let span = range.upperBound - range.lowerBound
                        let newValue = dragStartValue + (delta / 150) * span
                        let oldValue = value
                        value = (newValue / step).rounded() * step
                        value = min(max(value, range.lowerBound), range.upperBound)
                        onUserChange?(value)
                        onUserChangeWithOld?(oldValue, value)
                        // Option+Drag: forward delta to batch handler
                        if NSEvent.modifierFlags.contains(.option), let batch = onBatchDrag {
                            batch(value - dragStartValue)
                        }
                    }
                    .onEnded { _ in
                        isDragging = false
                        onDragStateChange?(false)
                        onBatchDragEnd?()
                    }
            )
            .onTapGesture(count: 2) {
                if let onDoubleClick { onDoubleClick(); return }
                // A knob with its own value and no reset: a double-click opens
                // the value for typing, as the Mixer's pan does (owner,
                // 2026-12-17: the Speaker and Headphone knobs jumped to -20).
                if defaultValue == nil, !externalReadout { beginEditing(); return }
                // Double-tap knob to reset to default
                if let def = defaultValue {
                    let oldValue = value
                    value = def
                    onUserChange?(value)
                    onUserChangeWithOld?(oldValue, value)
                }
            }
            .simultaneousGesture(
                TapGesture()
                    .modifiers(.option)
                    .onEnded { _ in
                        if let handler = onOptionClick {
                            handler()
                        } else if let def = defaultValue {
                            value = def
                            onUserChange?(value)
                        }
                    }
            )

            // Value readout — double-click to edit, text pre-selected
            if !externalReadout {
                // The value stays in the layout while typing and the field
                // sits over it, so nothing below moves (owner, 2026-12-17:
                // the taller bordered field pushed the panel down).
                Text(formatValue())
                    .font(ReadoutType.value)
                    .foregroundStyle(isDragging ? .primary : .secondary)
                    .opacity(isEditing ? 0 : 1)
                    .overlay(alignment: leadingLabel ? .leading : .center) {
                        if isEditing { editField.frame(width: size + 16) }
                    }
                    .onTapGesture(count: 2) { beginEditing() }
            }
        }
        // With a leading label the label, knob and value all start at the
        // column's edge, in line with the controls below (owner, 2026-12-17).
        .frame(width: leadingLabel ? nil : size + 16, alignment: leadingLabel ? .leading : .center)
        .resolvingFaceScheme(into: $faceScheme)
    }

    /// The face is larger when it carries a value, so the number fits.
    private var faceDiameter: CGFloat { size * (faceText == nil ? 0.6 : 0.68) }

    private func beginEditing() {
        editText = String(format: step >= 1 ? "%.0f" : "%.1f", value)
        isEditing = true
        editOpenedAt = Date()
        NotificationCenter.default.post(name: .rotaryKnobBeganEditing, object: editIdentity)
    }

    private var editField: some View {
        TextField("", text: $editText)
            .plainValueEntry()
            .font(ReadoutType.value)
            .multilineTextAlignment(.center)
            .textFieldStyle(.plain)
            .focused($editFocused)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(RackPalette.well))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 1))
            // Focus leaving the field (a click elsewhere) cancels, as Escape.
            // The first moments are left out: the end of the double-click
            // that opened the field can take the focus, and it is given back.
            .onChange(of: editFocused) { _, focused in
                if !focused, Date().timeIntervalSince(editOpenedAt) > 0.3 { isEditing = false }
            }
            .onSubmit {
                // A typed value goes to the unit like a drag does; before,
                // it only changed the knob (owner, 2026-12-17).
                if let parsed = Double(editText) {
                    let oldValue = value
                    value = min(max(parsed, range.lowerBound), range.upperBound)
                    value = (value / step).rounded() * step
                    onUserChange?(value)
                    onUserChangeWithOld?(oldValue, value)
                }
                isEditing = false
            }
            .onExitCommand { isEditing = false }
            .onReceive(NotificationCenter.default.publisher(for: .rotaryKnobBeganEditing)) { note in
                if (note.object as? UUID) != editIdentity { isEditing = false }
            }
            .onAppear {
                DispatchQueue.main.async {
                    editFocused = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
                    }
                }
                // The end of a double-click can take the focus back as the
                // field appears; give it the focus again once that has passed.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    guard isEditing, !editFocused else { return }
                    editFocused = true
                    DispatchQueue.main.async {
                        NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
                    }
                }
            }
    }

    private func formatValue() -> String {
        let numStr = step >= 1 ? String(format: "%.0f", value) : String(format: "%.1f", value)
        return "\(numStr) \(unit)"
    }
}

/// Hit-testing area for the faders and knobs, deliberately larger than what is
/// drawn.
///
/// Two separate problems this solves.
///
/// The fader thumb OVER-TRAVELS: `thumbY` runs from `-overTravel` at maximum to
/// `usableHeight - overTravel` at minimum, so at either extreme roughly 11.5 pt
/// of the thumb sits outside the `GeometryReader`'s bounds. A plain
/// `.contentShape(Rectangle())` is clipped to those bounds, so the protruding
/// part of the thumb was visible but not grabbable -- worst exactly at 0 dB and
/// at the floor, which are the positions users park a fader at.
///
/// The knobs had no `contentShape` at all, so hit-testing fell back to the drawn
/// pixels: the arc stroke and the small centre circle were draggable, and the
/// transparent gap between them was not.
///
/// Expanding by a negative inset keeps layout untouched -- the frame, and so the
/// meter alignment across a rack, is unchanged; only the interactive region
/// grows. Horizontal growth is kept smaller than vertical because a fader's
/// neighbours are side by side, and where the shapes do overlap the later
/// sibling in the stack wins anyway.
struct GenerousHitArea: Shape {
    var dx: CGFloat
    var dy: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: -dx, dy: -dy))
    }
}

/// Arc shape for RotaryKnobView — draws a circular arc.
struct ArcShape: Shape {
    var startAngle: Double // degrees, 0 = right, -90 = top
    var endAngle: Double
    var lineWidth: CGFloat

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2 - lineWidth / 2
        var path = Path()
        path.addArc(center: center, radius: radius,
                     startAngle: .degrees(startAngle),
                     endAngle: .degrees(endAngle),
                     clockwise: false)
        return path
    }
}

/// Vertical fader control inspired by Logic Pro's channel faders.
/// Click-and-drag, Shift for fine mode, double-click readout to type value,
/// Option-click to reset to default.
///
/// Evidence: `og_source/maestro2/App/Views/APFaderControl.m` — vertical slider with knob image
struct FaderView: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let defaultValue: Double
    var height: CGFloat = 140
    var showScale: Bool = true
    /// When true, the value readout is hidden (managed externally by parent view).
    var externalReadout: Bool = false
    /// Called with delta when Option+Drag (batch fader mode). Parent applies to all targets.
    var onBatchDrag: ((Double) -> Void)? = nil
    /// Called once at drag start when Option is held (for snapshotting start levels).
    var onBatchDragStart: (() -> Void)? = nil
    var onBatchDragEnd: (() -> Void)? = nil
    /// Called for user-driven changes, including Option-click reset.
    var onUserChange: ((Double) -> Void)? = nil
    /// Called for user-driven changes with the value before the gesture.
    var onUserChangeWithOld: ((Double, Double) -> Void)? = nil

    var onDragStateChange: ((Bool) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    /// See `RotaryKnobView.faceScheme`.
    @State private var faceScheme: ColorScheme = .light

    @State private var isDragging = false
    @State private var isEditing = false
    @State private var editText = ""
    @State private var dragStartValue: Double = 0
    @State private var dragStartY: CGFloat = 0

    private let trackWidth: CGFloat = 5
    /// A slim cap, after the owner's mockup (2026-12-17); it was 24 pt tall.
    var thumbHeight: CGFloat = 16
    var thumbWidth: CGFloat = 28

    private var normalizedValue: Double {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        // A Symphony can hold a trim outside the range: the cap stays on the track.
        return min(max((value - range.lowerBound) / span, 0), 1)
    }

    /// Whether the fader is currently being dragged (exposed for external readout styling).
    var dragging: Bool { isDragging }

    /// Extra travel beyond the normal range so the thumb center reaches
    /// the very top and bottom of the adjacent LED meter. Half the cap less
    /// half a point: 11.5 for the old 24 pt cap, so the centre line lands
    /// where it always did whatever the cap's height.
    private var overTravel: CGFloat { thumbHeight / 2 - 0.5 }

    private func reportUserChange(oldValue: Double, newValue: Double) {
        onUserChange?(newValue)
        onUserChangeWithOld?(oldValue, newValue)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Value readout — double-click to edit, text pre-selected
            if !externalReadout {
                if isEditing {
                    TextField("", text: $editText)
                        .plainValueEntry()
                        .font(ReadoutType.value)
                        .frame(width: 40)
                        .multilineTextAlignment(.center)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            if let parsed = Double(editText) {
                                value = min(max(parsed, range.lowerBound), range.upperBound)
                                value = (value / step).rounded() * step
                            }
                            isEditing = false
                        }
                        .onExitCommand { isEditing = false }
                        .onAppear {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
                            }
                        }
                } else {
                    Text(String(format: step >= 1 ? "%.0f" : "%.1f", value))
                        .font(ReadoutType.value.weight(.medium))
                        .foregroundStyle(isDragging ? .primary : .secondary)
                        .lineLimit(1)
                        .frame(width: 40)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(RackPalette.well)
                        )
                        .onTapGesture(count: 2) {
                            editText = String(format: step >= 1 ? "%.0f" : "%.1f", value)
                            isEditing = true
                        }
                }
            }

            // Fader body — .top alignment ensures fader track top aligns with adjacent meter top
            // (scale canvas is taller due to labelPad; without .top, center alignment pushes track down)
            HStack(alignment: .top, spacing: 2) {
                // Scale markings
                if showScale {
                    faderScale
                }

                // Track + Thumb — overTravel extends the usable range so the thumb
                // center line aligns with the very top/bottom of the adjacent meter.
                GeometryReader { geo in
                    let usableHeight = geo.size.height - thumbHeight + overTravel * 2
                    let thumbY = -overTravel + usableHeight * (1 - normalizedValue)

                    ZStack(alignment: .top) {
                        // Track groove — adaptive
                        RoundedRectangle(cornerRadius: 2)
                            .fill(RackPalette.faderTrack)
                            .frame(width: trackWidth, height: geo.size.height)
                            .frame(maxWidth: .infinity)

                        // No fill below the cap: a plain groove, as Apogee's
                        // fader (`og_source/maestro2/App/Views/APFaderCell.m`
                        // draws only its groove images) and current mixers
                        // (owner, 2026-12-17).

                        // Thumb / Cap — adaptive
                        RoundedRectangle(cornerRadius: 3)
                            .fill(
                                LinearGradient(
                                    colors: ControlFace.faderThumb(faceScheme),
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: thumbWidth, height: thumbHeight)
                            .overlay(
                                // Center line on thumb
                                Rectangle()
                                    .fill(ControlFace.faderLine(faceScheme))
                                    .frame(width: thumbWidth - 8, height: 1)
                            )
                            .overlay(RoundedRectangle(cornerRadius: 3)
                                .strokeBorder(Color.black.opacity(0.25), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                            .offset(y: thumbY)
                            .frame(maxWidth: .infinity)
                    }
                    // Generous, and taller than the bounds so the over-travelled
                    // thumb stays grabbable at both extremes. See GenerousHitArea.
                    .contentShape(GenerousHitArea(dx: 10, dy: overTravel + 8))
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { gesture in
                                if !isDragging {
                                    isDragging = true
                                    onDragStateChange?(true)
                                    // A whole-step fader holding a fraction
                                    // (a level saved before it stepped in
                                    // whole dB) starts from the step below,
                                    // the level that is playing, so a click
                                    // without movement changes nothing heard.
                                    dragStartValue = step >= 1 ? (value / step).rounded(.down) * step
                                        : min(max(value, range.lowerBound), range.upperBound)
                                    dragStartY = gesture.startLocation.y
                                    // Snapshot batch start levels if Option held
                                    if NSEvent.modifierFlags.contains(.option) {
                                        onBatchDragStart?()
                                    }
                                }
                                let sensitivity: Double = NSEvent.modifierFlags.contains(.shift) ? 0.25 : 1.0
                                let deltaY = (dragStartY - gesture.location.y) * sensitivity
                                let span = range.upperBound - range.lowerBound
                                let newValue = dragStartValue + (deltaY / Double(usableHeight)) * span
                                let steppedValue = (newValue / step).rounded() * step
                                let oldValue = value
                                value = min(max(steppedValue, range.lowerBound), range.upperBound)
                                reportUserChange(oldValue: oldValue, newValue: value)
                                // Option+Drag: forward delta to batch handler
                                if NSEvent.modifierFlags.contains(.option), let batch = onBatchDrag {
                                    batch(value - dragStartValue)
                                }
                            }
                            .onEnded { gesture in
                                isDragging = false
                                onDragStateChange?(false)
                                onBatchDragEnd?()
                                // A double-click that did not move: reset, read
                                // from the mouse event itself (the drag above
                                // starts at distance 0 and can swallow taps).
                                if abs(gesture.translation.height) < 2,
                                   (NSApp.currentEvent?.clickCount ?? 0) >= 2 {
                                    let oldValue = value
                                    value = defaultValue
                                    reportUserChange(oldValue: oldValue, newValue: value)
                                }
                            }
                    )
                    // Apogee's APFaderCell reset value is zero by default
                    // (og_source/maestro2/App/Views/APFaderCell.m:35-36, 180-184).
                    // Simultaneous: the drag above starts at distance 0 and
                    // otherwise takes every click, so a double-click never fired.
                    .simultaneousGesture(
                        TapGesture(count: 2).onEnded {
                            let oldValue = value
                            value = defaultValue
                            reportUserChange(oldValue: oldValue, newValue: value)
                        }
                    )
                    .simultaneousGesture(
                        TapGesture()
                            .modifiers(.option)
                            .onEnded { _ in
                                // The drag above starts at distance 0, so this
                                // click has already opened an Option-drag (a
                                // group move) whose owner ignores single
                                // changes while it is open. Close it first, or
                                // the reset is shown but never sent to the
                                // unit (reported 2026-12-03).
                                onBatchDragEnd?()
                                let oldValue = value
                                value = defaultValue
                                reportUserChange(oldValue: oldValue, newValue: defaultValue)
                            }
                    )
                }
                .frame(width: thumbWidth + 4, height: height)
            }

        }
        .resolvingFaceScheme(into: $faceScheme)
    }

    /// Canvas-drawn fader scale with major/minor tick hierarchy.
    /// Major ticks get labels + long marks; minor ticks get short marks only.
    /// Emphasis on unity/default value (0 for gain, 0 for trim).
    @ViewBuilder
    private var faderScale: some View {
        let major = majorMarks()
        let minor = minorMarks()
        // Extra height so top/bottom labels aren't clipped by Canvas frame
        let labelPad: CGFloat = 6
        Canvas { context, size in
            let h = size.height - labelPad * 2
            let span = range.upperBound - range.lowerBound
            guard span > 0 else { return }
            // Match the extended travel range used by the thumb
            let usable = h - CGFloat(thumbHeight) + overTravel * 2
            let topPad = CGFloat(thumbHeight) / 2 - overTravel + labelPad

            for val in major {
                let norm = (val - range.lowerBound) / span
                let y = topPad + usable * CGFloat(1 - norm)
                let isDefault = abs(val - defaultValue) < 0.01
                let lineWidth: CGFloat = isDefault ? 1.0 : 0.5
                let tickLen: CGFloat = isDefault ? 8 : 6
                let opacity: Double = isDefault ? 0.7 : 0.4

                // Tick mark
                var tick = Path()
                tick.move(to: CGPoint(x: size.width - tickLen, y: y))
                tick.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(tick, with: .color(.gray.opacity(opacity)), lineWidth: lineWidth)

                // Label
                let label = formatDB(val)
                let text = Text(label)
                    .font(ReadoutType.scale(size: isDefault ? 8 : 7.5, weight: isDefault ? .semibold : .regular))
                    .foregroundColor(.gray.opacity(isDefault ? 0.9 : 0.6))
                context.draw(text, at: CGPoint(x: size.width - tickLen - 2, y: y), anchor: .trailing)
            }

            for val in minor {
                let norm = (val - range.lowerBound) / span
                let y = topPad + usable * CGFloat(1 - norm)

                var tick = Path()
                tick.move(to: CGPoint(x: size.width - 3, y: y))
                tick.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(tick, with: .color(.gray.opacity(0.25)), lineWidth: 0.5)
            }
        }
        .frame(width: 24, height: height + labelPad * 2)
        .offset(y: -labelPad) // shift up so marks align with meter segments
    }

    /// Major scale marks — labeled with tick + number.
    private func majorMarks() -> [Double] {
        if range.lowerBound == -2 && range.upperBound == 2 {
            return [-2, -1, 0, 1, 2]
        } else if range.lowerBound == -2 && range.upperBound == 0 {
            // An output's trim at -20 dBFS: whole dB, since quarters read "-0".
            return [-2, -1, 0]
        } else if range.lowerBound == -48 && range.upperBound == 0 {
            // Matches Input/Output meter scale: every 6 dB from -48 to 0
            return [-48, -42, -36, -30, -24, -18, -12, -6, 0]
        } else if range.lowerBound == -48 && range.upperBound == 6 {
            return [-48, -42, -36, -30, -24, -18, -12, -6, 0, 6]
        } else if range.lowerBound == -64 && range.upperBound == 0 {
            return [-64, -48, -36, -24, -12, 0]
        } else if range.upperBound == 85 {
            return [0, 10, 20, 40, 60, 85]
        }
        let step = (range.upperBound - range.lowerBound) / 4
        return stride(from: range.lowerBound, through: range.upperBound, by: step).map { $0 }
    }

    /// Minor scale marks — short ticks only (no labels).
    private func minorMarks() -> [Double] {
        let majors = Set(majorMarks())
        if range.lowerBound == -2 && range.upperBound == 2 {
            return [-1.5, -0.5, 0.5, 1.5].filter { !majors.contains($0) }
        } else if range.lowerBound == -2 && range.upperBound == 0 {
            return [-1.5, -0.5]
        } else if range.upperBound == 85 {
            return [5, 15, 30, 50, 70].filter { !majors.contains($0) }
        } else if range.lowerBound == -48 && range.upperBound == 0 {
            return [-45, -39, -33, -27, -21, -15, -9, -3].filter { !majors.contains($0) }
        } else if range.lowerBound == -48 && range.upperBound == 6 {
            return [-45, -39, -33, -27, -21, -15, -9, -3, 3].filter { !majors.contains($0) }
        } else if range.lowerBound == -64 && range.upperBound == 0 {
            return [-56, -42, -30, -18, -6].filter { !majors.contains($0) }
        }
        return []
    }

    private func formatDB(_ db: Double) -> String {
        if db == range.lowerBound && db < -50 { return "-∞" }
        return String(format: "%.0f", db)
    }
}

/// LED-style level meter inspired by Logic Pro's channel meters.
/// Segmented LEDs with green/yellow/orange/red zones, peak hold indicator.
/// Optional dB scale markings (Logic-style: 0,3,6,9,12,15,18,21,24,30,35,40,45,50,60).
///
/// Evidence: `og_source/maestro2/App/Views/APAudioMeterView.m` — 32-segment LED meter
struct LEDMeterView: View {
    /// Level and held peak, in dBFS. Read by the meter's lights alone.
    let read: LevelReading
    let label: String
    var height: CGFloat = 140
    var width: CGFloat = 8
    var showScale: Bool = false
    /// When true, scale is drawn on the left side of the meter (between fader and meter).
    var scaleOnLeft: Bool = false
    /// Meter range in dB below 0. Default 60 = -60..0 dBFS. Use 48 for A/D converter meters.
    var rangeDB: Double = 60
    /// When true, unlit segments show a muted version of their zone color.
    var showZoneColoring: Bool = false
    /// Horizontal offset for the label text (e.g. to nudge L closer to R in Master strip).
    var labelOffsetX: CGFloat = 0
    /// Vertical offset for the label text.
    var labelOffsetY: CGFloat = 0

    /// Read by the Over light alone.
    var isOver: @MainActor () -> Bool = { false }
    var onClear: (() -> Void)?

    private static let overHeight: CGFloat = 7   // about one segment, so it reads as one more light
    private static let segmentGap: CGFloat = 1
    /// Clear space between the Over LED and the top meter segment, so the LED
    /// reads as its own light, as in Apogee's meters.
    private static let overGap: CGFloat = 4
    static func indicatorSpace(shown: Bool) -> CGFloat { shown ? overHeight + overGap : 0 }
    private var indicatorSpace: CGFloat { Self.indicatorSpace(shown: onClear != nil) }

    private let segmentCount = 24
    private var scale: MeterScale { MeterScale(rangeDB: rangeDB, segmentCount: segmentCount) }

    /// Major dB marks (labeled) for the scale, computed from rangeDB.
    private var majorMarks: [Int] {
        if rangeDB == 48 {
            // A/D converter: every 6 dB, labeled with minus signs
            return [0, 6, 12, 18, 24, 30, 36, 42, 48]
        }
        // Default: Logic Pro-style for -60 to 0
        return [0, 3, 6, 9, 12, 15, 18, 21, 24, 30, 35, 40, 45, 50, 60]
    }

    /// Minor dB marks (tick only, no label) for perceptual density near 0 dB.
    private var minorMarks: [Int] {
        if rangeDB == 48 {
            return [3, 9]  // extra ticks near 0 for perceptual density
        }
        return []
    }

    var body: some View {
        VStack(spacing: 2) {
            HStack(alignment: .top, spacing: 0) {
                // Scale on left side (between fader and meter)
                if showScale && scaleOnLeft {
                    meterScaleCanvas(leftSide: true)
                }

                // LED segments
                if width > 0 {
                    let ladder = MeterLadderStyle(rangeDB: rangeDB, segmentCount: segmentCount, width: width,
                                                  segmentHeight: segmentHeight, segmentGap: Self.segmentGap,
                                                  showZoneColoring: showZoneColoring)
                    VStack(spacing: Self.overGap) {
                        if let onClear {
                            MeterOverLight(isOver: isOver, onClear: onClear, width: width,
                                           height: Self.overHeight, showZoneColoring: showZoneColoring)
                        }
                        MeterLadder(read: read, style: ladder)
                            .frame(width: width, height: ladder.height)
                    }
                    .frame(height: height)
                }

                // Scale on right side (default)
                if showScale && !scaleOnLeft {
                    meterScaleCanvas(leftSide: false)
                }
            }

            // Label
            if !label.isEmpty {
                // Centred under the LED column, not under column + scale: the
                // 30 pt scale beside the meter would otherwise pull it over.
                let scaleShift: CGFloat = showScale ? (scaleOnLeft ? 15 : -15) : 0
                Text(label)
                    .font(.system(size: 8))
                    .foregroundStyle(.tertiary)
                    .offset(x: labelOffsetX + scaleShift, y: labelOffsetY)
            }
        }
    }

    /// Canvas-drawn dB scale aligned to the very top and bottom of the meter.
    /// The canvas is slightly taller than the meter to prevent label clipping at extremes.
    private static let scaleWidth: CGFloat = 30
    private static let scalePad: CGFloat = 5  // extra space top/bottom for label text

    // Keep gain, trim and the preamp rows on the audio strip grid when USB carries no meters.
    static func emptyScaledLane(height: CGFloat, width: CGFloat) -> some View {
        Color.clear.frame(width: width + scaleWidth, height: height + 2 * scalePad)
            .accessibilityHidden(true)
    }

    private func meterScaleCanvas(leftSide: Bool) -> some View {
        // Its own view so the scale redraws only when the meter's size or range
        // changes, not at every meter level update (15 text labels per scale,
        // two scales per strip on the Mixer).
        MeterScaleMarks(leftSide: leftSide, height: height, indicatorSpace: indicatorSpace,
                        segmentHeight: segmentHeight, rangeDB: rangeDB,
                        majorMarks: majorMarks, minorMarks: minorMarks,
                        scale: scale, scalePad: Self.scalePad)
            .equatable()
            .frame(width: Self.scaleWidth, height: height + Self.scalePad * 2)
            .offset(y: -Self.scalePad)  // center the padded canvas on the meter
    }

    private var segmentHeight: CGFloat {
        return (height - indicatorSpace - CGFloat(segmentCount - 1) * Self.segmentGap) / CGFloat(segmentCount)
    }
}

/// The Over light above a meter: a separate light, styled like the meter's
/// segments, the unlit red zone colour when off and bright red when lit
/// (owner, 2026-11-23). It observes only whether it is lit.
private struct MeterOverLight: View {
    let isOver: @MainActor () -> Bool
    let onClear: () -> Void
    let width: CGFloat
    let height: CGFloat
    let showZoneColoring: Bool

    var body: some View {
        let lit = isOver()
        #if DEBUG
        let _ = DrawnControls.record?("Over", .toggle(onClear))
        #endif
        Button(action: onClear) {
            RoundedRectangle(cornerRadius: 1)
                .fill(lit ? MeterColors.lit(0) : MeterColors.unlit(0, zones: showZoneColoring))
                .frame(width: width, height: height)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear Meters")
        .accessibilityValue(lit ? "Over" : "No over")
        .maestroHelp("Over — click to clear meters")
    }
}

/// The dB marks beside an `LEDMeterView`. Equatable on its inputs, so the
/// Canvas is not redrawn when only the meter level changes.
private struct MeterScaleMarks: View, Equatable {
    let leftSide: Bool
    let height: CGFloat
    let indicatorSpace: CGFloat
    let segmentHeight: CGFloat
    let rangeDB: Double
    let majorMarks: [Int]
    let minorMarks: [Int]
    let scale: MeterScale
    let scalePad: CGFloat

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.leftSide == b.leftSide && a.height == b.height && a.indicatorSpace == b.indicatorSpace
            && a.rangeDB == b.rangeDB && a.majorMarks == b.majorMarks && a.minorMarks == b.minorMarks
    }

    var body: some View {
        Canvas { context, size in
            let h = size.height
            // Inset by scalePad so labels at 0 dB (top) and -rangeDB (bottom) aren't clipped
            let topY: CGFloat = scalePad + indicatorSpace + segmentHeight / 2
            let bottomY: CGFloat = h - scalePad - segmentHeight / 2

            // Major marks — labeled
            for db in majorMarks {
                // 0 stays on the top meter segment; the Over LED above it is a
                // separate light (owner, 2026-11-23, after Apogee's meters).
                let y = scale.perceptualY(db: Double(db), topCenter: Double(topY), bottomCenter: Double(bottomY))

                if leftSide {
                    // Tick on right edge (near meter)
                    var tick = Path()
                    tick.move(to: CGPoint(x: size.width - 5, y: y))
                    tick.addLine(to: CGPoint(x: size.width - 2, y: y))
                    context.stroke(tick, with: .color(.gray.opacity(0.5)), lineWidth: 0.5)

                    // Label right-aligned (before tick)
                    let label = rangeDB == 48
                        ? (db == 0 ? "0" : "-\(db)")
                        : "\(db)"
                    let text = Text(label)
                        .font(ReadoutType.scale(size: 8))
                        .foregroundColor(RackPalette.scaleText)
                    context.draw(text, at: CGPoint(x: size.width - 7, y: y), anchor: .trailing)
                } else {
                    // Tick on left edge (near meter)
                    var tick = Path()
                    tick.move(to: CGPoint(x: 2, y: y))
                    tick.addLine(to: CGPoint(x: 5, y: y))
                    context.stroke(tick, with: .color(.gray.opacity(0.5)), lineWidth: 0.5)

                    // Label left-aligned (after tick)
                    let label = rangeDB == 48
                        ? (db == 0 ? "0" : "-\(db)")
                        : "\(db)"
                    let text = Text(label)
                        .font(ReadoutType.scale(size: 8))
                        .foregroundColor(RackPalette.scaleText)
                    context.draw(text, at: CGPoint(x: 7, y: y), anchor: .leading)
                }
            }

            // Minor marks — tick only, no label (perceptual density near 0)
            for db in minorMarks {
                let y = scale.perceptualY(db: Double(db), topCenter: Double(topY), bottomCenter: Double(bottomY))
                if leftSide {
                    var tick = Path()
                    tick.move(to: CGPoint(x: size.width - 3, y: y))
                    tick.addLine(to: CGPoint(x: size.width - 1, y: y))
                    context.stroke(tick, with: .color(.gray.opacity(0.3)), lineWidth: 0.5)
                } else {
                    var tick = Path()
                    tick.move(to: CGPoint(x: 3, y: y))
                    tick.addLine(to: CGPoint(x: 5, y: y))
                    context.stroke(tick, with: .color(.gray.opacity(0.3)), lineWidth: 0.5)
                }
            }
        }
    }
}

// MARK: - Editable level readout (Mixer fader level, Input/Output trim)

/// What a page hands each of its value readouts so they edit one at a time and
/// Tab can move between them: which readout this is, which one the page is
/// editing, the page's keyboard focus, and the page's rule for the next and
/// previous readout.
struct LevelReadoutEntry<ID: Hashable> {
    /// This readout's identity among the page's readouts.
    let id: ID
    /// The readout the page is editing, or nil.
    let editing: Binding<ID?>
    /// The page's keyboard focus, one value per readout.
    let focus: FocusState<ID?>.Binding
    /// The readout Tab (`true`) or Shift-Tab (`false`) moves to from `id`, or
    /// nil at either end. See `LevelEntry.neighbour`.
    let neighbour: (_ id: ID, _ forward: Bool) -> ID?
}

/// Scroll identity of an Input or Output channel strip, so Tab can bring the
/// strip whose trim value is being edited into view.
struct TrimStripID: Hashable, Identifiable {
    var id: Int { strip }
    let strip: Int
    /// Two Symphony I/Os can be on one page, each with a strip 1.
    var unit: DeviceUnit = .a
}

/// Compact legacy-style dB readout. It is display-only until clicked, then
/// accepts a value clamped to `range` and rounded to `step` — the same limits
/// as the fader it sits under — and commits with Return (Escape cancels). Tab
/// commits and moves to the next readout on the page, Shift-Tab to the
/// previous one. Keeping this outside FaderView also lets the parent align one
/// readout beneath a stereo fader pair, as the original Maestro did.
///
/// Used for the Mixer's fader level and for the Input and Output trim values
/// (Symphony I/O User's Guide p. 55 item 6). The parsing and the Tab order are
/// `LevelEntry` in MaestroCore, where they are unit-tested.
struct EditableLevelReadout<ID: Hashable>: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let entry: LevelReadoutEntry<ID>
    /// Optional domain parser and formatter for readouts whose text is not a plain number.
    var parseTypedValue: ((String) -> Double?)? = nil
    var displayText: ((Double) -> String)? = nil
    /// Fixed height of the pill, or nil to hug the text with a little padding.
    var height: CGFloat? = 22
    /// When true, nothing is drawn until editing starts, and the field then
    /// sits on its own small pill (the Mixer's pan, typed inside the knob).
    var fieldOnly = false
    @State private var editText = ""
    @Environment(\.isEnabled) private var isEnabled

    private var isEditing: Bool { entry.editing.wrappedValue == entry.id }

    /// Apply the typed text (unless cancelled or not a number), then either
    /// hand editing to `next` or stop editing altogether.
    private func finishEditing(commit: Bool, movingTo next: ID? = nil) {
        if commit, let typed = (parseTypedValue?(editText) ?? LevelEntry.value(typed: editText, range: range, step: step)),
           typed != value {
            value = typed
        }
        if let next {
            // The next readout takes keyboard focus as its field appears.
            entry.editing.wrappedValue = next
            return
        }
        entry.editing.wrappedValue = nil
        entry.focus.wrappedValue = nil
        NSApp.keyWindow?.endEditing(for: nil)
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    private var field: some View {
        let move = { (forward: Bool) in
            finishEditing(commit: true, movingTo: entry.neighbour(entry.id, forward))
        }
        #if DEBUG
        let _ = DrawnControls.tab?(move)
        #endif
        return TextField("", text: $editText)
            .plainValueEntry()
            .font(ReadoutType.value)
            .multilineTextAlignment(.center)
            .textFieldStyle(.plain)
            .focused(entry.focus, equals: entry.id)
            .onSubmit { finishEditing(commit: true) }
            .onExitCommand { finishEditing(commit: false) }
            // Tab arrives as "\t"; Shift-Tab as the back-tab character.
            .onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")]) { press in
                let forward = press.key == .tab && !press.modifiers.contains(.shift)
                move(forward)
                return .handled
            }
            .onAppear {
                editText = displayText?(value) ?? LevelEntry.text(for: value, step: step)
                DispatchQueue.main.async {
                    entry.focus.wrappedValue = entry.id
                    // Wait for AppKit to install the field editor before
                    // selecting, so the first keystroke replaces the
                    // displayed value instead of appending to it.
                    DispatchQueue.main.async {
                        NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
                    }
                }
                // The end of a double-click can take the focus back as the
                // field appears, leaving it open with no cursor (owner,
                // 2026-12-17). Give it the focus again once that has passed.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    guard isEditing, entry.focus.wrappedValue != entry.id else { return }
                    entry.focus.wrappedValue = entry.id
                    DispatchQueue.main.async {
                        NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
                    }
                }
            }
    }

    var body: some View {
        #if DEBUG
        let _ = DrawnControls.record?("level", .level($value))
        #endif
        if fieldOnly {
            Color.clear
                .overlay {
                    if isEditing {
                        field
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4).fill(RackPalette.well))
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 1))
                    }
                }
                .allowsHitTesting(isEditing)
                .onChange(of: entry.focus.wrappedValue) { old, new in
                    if old == entry.id, new != entry.id, isEditing {
                        entry.editing.wrappedValue = nil
                    }
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled, isEditing { entry.editing.wrappedValue = nil }
                }
                .onDisappear {
                    if isEditing { entry.editing.wrappedValue = nil }
                }
        } else {
            pill
        }
    }

    private var pill: some View {
        // The value text stays in the layout while editing, so the pill keeps
        // its size and the strip does not move when the field appears.
        Text(displayText?(value) ?? LevelEntry.text(for: value, step: step))
            .font(ReadoutType.value)
            .foregroundStyle(.primary.opacity(0.88))
            .lineLimit(1)
            .opacity(isEditing ? 0 : 1)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            // The larger type keeps the pill's old height (15 pt) when it hugs its text.
            .padding(.vertical, height == nil ? 1 : 0)
            .overlay { if isEditing { field } }
            .background(RoundedRectangle(cornerRadius: 4).fill(RackPalette.well))
            .contentShape(Rectangle())
            .onTapGesture {
                if !isEditing { entry.editing.wrappedValue = entry.id }
            }
            // Keyboard focus left the field some other way (a click elsewhere):
            // stop editing and keep the value as it was.
            .onChange(of: entry.focus.wrappedValue) { old, new in
                if old == entry.id, new != entry.id, isEditing {
                    entry.editing.wrappedValue = nil
                }
            }
            // A readout that becomes disabled or hidden is no longer editing.
            .onChange(of: isEnabled) { _, enabled in
                if !enabled, isEditing { entry.editing.wrappedValue = nil }
            }
            .onDisappear {
                if isEditing { entry.editing.wrappedValue = nil }
            }
    }
}

enum StripRackSizing {
    static func height(in viewport: CGFloat) -> CGFloat {
        max(0, viewport - 34) // vertical rack padding and the non-overlay scrollbar
    }
}

/// A long rack opens with the strips in view; the others hold their exact
/// place and are built a few at a time right after. Everything is built within
/// moments, so scrolling never has to build a strip.
enum StripBuildOrder {
    /// A strip with its card: 112 and 5 on each side.
    static let stripWidth: CGFloat = 122
    /// Racks up to this long are built at once.
    static let deferAbove = 24
    static let batch = 2
    /// Milliseconds between batches.
    static let interval = 20

    /// The build step of each strip that waits; one that is absent is built at once.
    @MainActor static func steps<ID: Hashable>(_ ids: [ID], openingOffset: CGFloat, deferAbove: Int = deferAbove) -> [ID: Int] {
        let width = (WindowDocumentBridge.currentWindow ?? NSApp?.keyWindow ?? NSApp?.mainWindow)?.frame.width ?? 1440
        return steps(ids, openingOffset: openingOffset, viewportWidth: width, deferAbove: deferAbove)
    }

    /// `openingOffset` is negative for strips that start right of the page's edge.
    static func steps<ID: Hashable>(_ ids: [ID], openingOffset: CGFloat, viewportWidth: CGFloat,
                                    deferAbove: Int = deferAbove) -> [ID: Int] {
        guard ids.count > deferAbove else { return [:] }
        // Unit labels and dividers push strips right, so the first one in view
        // can be a few before this.
        let last = min(ids.count, max(0, Int(((openingOffset + viewportWidth) / stripWidth).rounded(.up))))
        let first = max(0, min(Int(openingOffset / stripWidth) - 5, last - 1))
        let waiting = Array(ids[last...]) + ids[..<first].reversed()
        return Dictionary(uniqueKeysWithValues: waiting.enumerated().map { ($1, $0 / batch + 1) })
    }

    /// The same for one converter per row: the part of each row that is in
    /// view first, for the rows that fit the window, then the rest.
    @MainActor static func steps<ID: Hashable>(rows: [[ID]], openingOffset: CGFloat) -> [ID: Int] {
        let size = (WindowDocumentBridge.currentWindow ?? NSApp?.keyWindow ?? NSApp?.mainWindow)?.frame.size ?? CGSize(width: 1440, height: 900)
        return steps(rows: rows, openingOffset: openingOffset, viewport: size)
    }

    static func steps<ID: Hashable>(rows: [[ID]], openingOffset: CGFloat, viewport: CGSize) -> [ID: Int] {
        guard rows.joined().count > deferAbove else { return [:] }
        let first = max(0, Int(openingOffset / stripWidth) - 2)
        let last = Int(((openingOffset + viewport.width) / stripWidth).rounded(.up))
        var height: CGFloat = 0, waiting: [ID] = []
        for row in rows {
            let inView = height < viewport.height
            height += row.isEmpty ? 45 : 267
            waiting += row.enumerated().filter { !inView || $0.offset >= last || $0.offset < first }.map(\.element)
        }
        return Dictionary(uniqueKeysWithValues: waiting.enumerated().map { ($1, $0 / batch + 1) })
    }

    /// Each strip's step, decided once when it appears: a later redraw, after
    /// scrolling, must not send a built strip back to waiting.
    @MainActor final class Memory<ID: Hashable> {
        /// The steps of the strips on the page; 0 for one built at once.
        private var known: [ID: Int] = [:]
        private var stacked = false

        /// `rows` when each converter has its own row.
        func steps(_ ids: [ID], openingOffset: CGFloat, rows: [[ID]]? = nil,
                   deferAbove: Int = StripBuildOrder.deferAbove) -> [ID: Int] {
            // Changing the layout makes every strip anew.
            if stacked != (rows != nil) { known = [:]; stacked = rows != nil }
            return steps(ids) {
                if let rows { return StripBuildOrder.steps(rows: rows, openingOffset: openingOffset) }
                return StripBuildOrder.steps(ids, openingOffset: openingOffset, deferAbove: deferAbove)
            }
        }

        func steps(_ ids: [ID], opening: () -> [ID: Int]) -> [ID: Int] {
            let added = ids.filter { known[$0] == nil }
            if !added.isEmpty || ids.count != known.count {
                let first = known.isEmpty ? opening() : [:]
                // Strips added to an open page (a converter unfolded): about a
                // window of them at once, the rest in turn.
                let late = known.isEmpty ? [] : added.dropFirst(10)
                let waiting = Dictionary(uniqueKeysWithValues: late.enumerated().map { ($1, $0 / batch + 1) })
                known = Dictionary(uniqueKeysWithValues: ids.map { ($0, known[$0] ?? first[$0] ?? waiting[$0] ?? 0) })
            }
            return known.filter { $0.value > 0 }
        }
    }
}

/// A strip that waits is drawn over a frame of the strip's exact size, so
/// building it does not lay out the rack again.
private struct DeferredStrip<Content: View>: View {
    let step: Int?
    /// What it will need, so the row does not grow as the strips are built.
    let height: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var built = false

    var body: some View {
        if let step {
            // Once built it counts toward the row's height like any other strip.
            ZStack(alignment: .top) {
                if built {
                    content()
                } else {
                    Color.clear
                        .frame(width: StripBuildOrder.stripWidth)
                        .frame(minHeight: 0, idealHeight: height, maxHeight: .infinity)
                }
            }
                .task {
                    guard !built else { return }
                    try? await Task.sleep(for: .milliseconds(60 + StripBuildOrder.interval * step))
                    guard !Task.isCancelled else { return }
                    built = true
                }
        } else {
            content()
        }
    }
}

/// Analog strips and the intervening unit labels share one grid on both I/O pages.
struct AnalogChannelStrips<Item: Identifiable, Before: View, Strip: View>: View {
    let indices: [Item]
    /// True when a section without the strip fill (monitor, DIGITAL) follows
    /// the last strip, whose outer corners are then rounded.
    var sectionFollows = false
    /// True for a strip that `before` puts a bare label column in front of (a
    /// converter unit). The strips on both sides of the label are rounded and
    /// take no divider, as at every other section boundary.
    var startsSection: (Item) -> Bool = { _ in false }
    /// True for the first strip of a folded converter: its label column stays
    /// and its strips are left out.
    var isFolded: (Item) -> Bool = { _ in false }
    /// One row for each section, for a container that stacks them.
    var isStacked = false
    /// Where the page opens scrolled to; those strips are built first.
    var openingOffset: CGFloat = 0
    /// Up to this many strips are built at once: fewer beside another unit's.
    var deferAbove = StripBuildOrder.deferAbove
    /// What a strip needs, for those not built yet; 0 leaves it to the others.
    var stripHeight: CGFloat = 0
    @ViewBuilder var before: (Item) -> Before
    @ViewBuilder var strip: (Item) -> Strip
    @State private var order = StripBuildOrder.Memory<Item.ID>()

    var body: some View {
        let starts = Set(indices.filter(startsSection).map(\.id))
        let hidden = foldedStrips(starts)
        let shown = indices.map(\.id).filter { !hidden.contains($0) }
        let steps = order.steps(shown, openingOffset: openingOffset, rows: isStacked ? rows(starts, hidden) : nil,
                                deferAbove: deferAbove)
        if isStacked { stack(starts, hidden, steps) } else { line(starts, hidden, steps) }
    }

    private func rows(_ starts: Set<Item.ID>, _ hidden: Set<Item.ID>) -> [[Item.ID]] {
        sections(starts).map { $0.map(\.id).filter { !hidden.contains($0) } }
    }

    private func sections(_ starts: Set<Item.ID>) -> [[Item]] {
        indices.reduce(into: []) { rows, item in
            if rows.isEmpty || starts.contains(item.id) { rows.append([]) }
            rows[rows.count - 1].append(item)
        }
    }

    private func stack(_ starts: Set<Item.ID>, _ hidden: Set<Item.ID>, _ steps: [Item.ID: Int]) -> some View {
        ForEach(sections(starts), id: \.first!.id) { row in
            HStack(alignment: .top, spacing: 0) {
                before(row[0]).pinnedToPageEdge(true)
                ForEach(row.filter { !hidden.contains($0.id) }) { item in
                    if item.id != row[0].id { RackDivider() }
                    DeferredStrip(step: steps[item.id], height: stripHeight) { strip(item) }
                        .rackCardRounding(leading: item.id == row[0].id, trailing: item.id == row.last?.id)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func line(_ starts: Set<Item.ID>, _ hidden: Set<Item.ID>, _ steps: [Item.ID: Int]) -> some View {
        let beforeStart = Set(zip(indices, indices.dropFirst()).filter { starts.contains($1.id) }.map(\.0.id))
        ForEach(indices) { item in
            before(item)
            if !hidden.contains(item.id) {
                if item.id != indices.first?.id, !starts.contains(item.id) { RackDivider() }
                DeferredStrip(step: steps[item.id], height: stripHeight) { strip(item) }
                    .rackCardRounding(leading: starts.contains(item.id),
                                      trailing: beforeStart.contains(item.id)
                                          || (sectionFollows && item.id == indices.last?.id))
            }
        }
    }

    private func foldedStrips(_ starts: Set<Item.ID>) -> Set<Item.ID> {
        var hidden: Set<Item.ID> = [], folded = false
        for item in indices {
            if starts.contains(item.id) { folded = isFolded(item) }
            if folded { hidden.insert(item.id) }
        }
        return hidden
    }
}

struct DigitalCoaxColumn<Menus: View>: View {
    let isInput: Bool
    /// The panel's whole width, where it lines up with other columns.
    var width: CGFloat?
    @ViewBuilder var menus: () -> Menus

    var body: some View {
        VStack(spacing: 8) {
            // A section label set like "Speaker", not a strip's name box,
            // and starting where the SPDIF labels and menus do.
            Text("Digital")
                .font(ControlPanelTitle.font)
                .foregroundStyle(ControlPanelTitle.color)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            menus()
        }
        // The menus' own width, so everything starts at one edge, 10 pt from
        // the panel's edge and line like the Speaker controls (owner, 2026-12-17).
        .frame(width: width.map { $0 - 20 } ?? (isInput ? 90 : 100))
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
    }
}

// MARK: - Dropdown menus

/// The label of every dropdown menu button: its icon or text, then one small,
/// thin, subdued chevron centred on it. One convention for icon-only and
/// text menus (owner, 2026-12-16): the system's own indicator was as heavy as
/// the content and, on icon menus, read as part of the icon.
struct DropdownLabel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .center, spacing: 4) {
            // As the system's borderless menu button draws its label.
            content.fontWeight(.medium).foregroundStyle(.primary)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .regular))
                .foregroundStyle(.secondary)
                // Optical centre: a down chevron's weight sits low.
                .offset(y: 0.5)
                .accessibilityHidden(true)
        }
        // The whole label, gaps included, takes the click.
        .contentShape(Rectangle())
    }
}

extension View {
    /// A menu whose label is a `DropdownLabel`: borderless, sized to its
    /// label, and without the system indicator the label replaces.
    func dropdownMenuStyle() -> some View {
        menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }

    /// A menu that sits in a row of small bordered buttons (Reset Defaults
    /// beside Show Trims and Reset Trims): the same small bordered button,
    /// its text at the buttons' size and weight, with a small arrow (owner,
    /// 2026-12-17: it was larger and heavier than its neighbours).
    func borderedDropdownMenuStyle() -> some View {
        menuStyle(.button).buttonStyle(.bordered).controlSize(.small).menuIndicator(.hidden).fixedSize()
    }
}

/// The label for `borderedDropdownMenuStyle`: the text as the button draws
/// it, and a small arrow.
struct BorderedDropdownLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "chevron.down")
                .font(.system(size: 7, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Loading without flashing

/// How long a load may take before a page shows that it is loading (greyed
/// controls, placeholder bars, a spinner). A load shorter than this ends
/// before such a look could be read, so drawing it only flashed the page:
/// at every launch the Input page turned grey and back, Device Settings
/// swapped in placeholders (owner, 2026-12-18). Until then the page keeps
/// its look, refuses clicks, and its values change in place when they arrive.
enum PageLoading {
    static let lookDelay: Duration = .seconds(1)
}

/// Refuses clicks while `loading`, and draws the content disabled only once
/// the load has lasted `PageLoading.lookDelay`.
struct RefusesInputWhileLoading: ViewModifier {
    let loading: Bool
    @State private var slow = false

    func body(content: Content) -> some View {
        content
            .disabled(loading && slow)
            .allowsHitTesting(!loading)
            // VoiceOver's actions too, not only clicks.
            .accessibilityRespondsToUserInteraction(!loading)
            .task(id: loading) {
                guard loading else { slow = false; return }
                try? await Task.sleep(for: PageLoading.lookDelay)
                if !Task.isCancelled { slow = true }
            }
    }
}

extension View {
    func refusesInputWhileLoading(_ loading: Bool) -> some View {
        modifier(RefusesInputWhileLoading(loading: loading))
    }
}

// MARK: - Channel strip standard

/// The sizes every channel strip shares (Input, Output, Mixer, and the
/// digital pair columns), so like things are the same size on every page
/// (owner, 2026-12-16).
enum ChannelStripStandard {
    /// Strip title: 11 pt bold rounded.
    static let titleFont = Font.system(size: 11, weight: .bold, design: .rounded)
    /// One meter bar: a channel's own, with or without a trim fader or gain
    /// knob beside it, and each bar of a digital pair.
    static let meterBarWidth: CGFloat = 10
    /// An Input or Output strip, its inner margins included.
    static let width: CGFloat = 122
}

/// A strip's title at the standard size. It is only made smaller when the
/// name does not fit at full size ("SPDIF Opt 1/2" on a pair column):
/// `minimumScaleFactor` by itself let titles that fit be drawn smaller than
/// the strips beside them (ADAT pairs and Mixer strips, macOS 26).
struct ChannelStripTitle: View {
    let text: String
    /// The smallest scale for a name that does not fit; 1 truncates instead.
    var minimumScale: CGFloat = 1

    var body: some View {
        // The hidden full-size line fixes the row's height: a name drawn
        // smaller or truncated must not make its strip shorter than the
        // strips beside it (a long Mixer label did; owner, 2026-12-16).
        ZStack {
            Text("Xg").font(ChannelStripStandard.titleFont).lineLimit(1).hidden()
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                title.fixedSize()
                title.minimumScaleFactor(minimumScale).truncationMode(.tail)
            }
        }
    }

    private var title: some View {
        Text(text).font(ChannelStripStandard.titleFont).lineLimit(1)
    }
}

extension View {
    /// The faint card every column of a channel rack sits on: strips, digital
    /// pairs, the monitor section and the DIGITAL column alike. With every
    /// column a card, the dividers between them all read the same, and no
    /// divider doubles as the edge of one card beside a bare column (owner,
    /// 2026-12-16).
    func channelRackCard() -> some View { background(ChannelRackCardFill()) }

    /// Rounds a strip card's corners on the side that faces a section drawn
    /// without the strip fill, as the rack's own first and last corners are
    /// (owner, 2026-12-16). No divider goes on that side.
    func rackCardRounding(leading: Bool = false, trailing: Bool = false) -> some View {
        environment(\.rackCardRounding, RackCardRounding(leading: leading, trailing: trailing))
    }

    /// A row of rack columns as one shape: square cards sliced by full-height
    /// dividers, rounded only at the rack's four outer corners (owner,
    /// 2026-12-16: each card's own rounded corners left notches beside every
    /// divider). Apply where the row is exactly as tall as its columns.
    /// Stacked rows round their own corners, so there the rack stays square.
    func channelRack(isStacked: Bool = false) -> some View {
        clipShape(RoundedRectangle(cornerRadius: isStacked ? 0 : ChannelRackStyle.cornerRadius))
    }
}

struct RackCardRounding: Equatable {
    var leading = false
    var trailing = false
}

private struct RackCardRoundingKey: EnvironmentKey {
    static let defaultValue = RackCardRounding()
}

extension EnvironmentValues {
    /// App Settings › "Hide the prefix letter in Input and Output Routing",
    /// off with two Symphony I/Os (`RoutingGridView`).
    @Entry var hidesRoutingNamePrefix: Bool = false

    var rackCardRounding: RackCardRounding {
        get { self[RackCardRoundingKey.self] }
        set { self[RackCardRoundingKey.self] = newValue }
    }
}

/// The fill behind one rack column.
struct ChannelRackCardFill: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.rackCardRounding) private var rounding

    var body: some View {
        let leading: CGFloat = rounding.leading ? ChannelRackStyle.cornerRadius : 0
        let trailing: CGFloat = rounding.trailing ? ChannelRackStyle.cornerRadius : 0
        UnevenRoundedRectangle(topLeadingRadius: leading, bottomLeadingRadius: leading,
                               bottomTrailingRadius: trailing, topTrailingRadius: trailing)
            // Lighter than the page in both modes (`RackPalette`).
            .fill(RackPalette.strip)
    }
}

/// The line between rack columns on the Input, Output and Mixer pages. A
/// plain Divider at 0.4 all but vanished in the macOS 26 style, while the
/// Mixer's own line stayed visible (owner, 2026-12-16). Light is right at
/// 0.4; dark needs the full separator colour or the line matches the strips.
struct RackDivider: View {
    @Environment(\.colorScheme) private var colorScheme
    /// Replaces the strip divider colour (the control panel's own lines).
    var color: Color? = nil

    static func color(_ scheme: ColorScheme) -> Color {
        RackPalette.divider
    }

    var body: some View {
        Divider().hidden()
            .overlay(Rectangle().fill(color ?? Self.color(colorScheme)))
            .accessibilityHidden(true)
    }
}

/// The outline of a section between strips (the monitor and DIGITAL columns):
/// the rack's corner radius and the dividers' colour and weight, so those
/// controls do not float on the page (owner, 2026-12-17).
private struct RackSectionOutline: ViewModifier {
    /// False for the rack's first column, which starts at the page margin.
    var leadingGap = true
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .frame(maxHeight: .infinity, alignment: .top)
            // Its own tone and room on either side, so it reads as the unit's
            // controls rather than one more channel strip (owner, 2026-12-17).
            .background(RackPalette.controlPanel,
                        in: RoundedRectangle(cornerRadius: ChannelRackStyle.cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: ChannelRackStyle.cornerRadius)
                .strokeBorder(RackPalette.outline.opacity(0.5), lineWidth: 0.5))
            .padding(.leading, leadingGap ? ChannelRackStyle.sectionGap : 0)
            .padding(.trailing, ChannelRackStyle.sectionGap)
    }
}

extension View {
    func rackSectionOutline(leadingGap: Bool = true) -> some View {
        modifier(RackSectionOutline(leadingGap: leadingGap))
    }
}

/// "Show Trims" / "Hide Trims" at the width of the wider of the two, so the
/// button and the rest of its row keep their place when it is clicked
/// (owner, 2026-12-17).
struct TrimsToggleLabel: View {
    let shown: Bool

    var body: some View {
        ZStack {
            Text("Show Trims").hidden()
            Text("Hide Trims").hidden()
            Text(shown ? "Hide Trims" : "Show Trims")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(shown ? "Hide Trims" : "Show Trims")
    }
}

/// The row of buttons above the strips or grid on Input, Output, Mixer and
/// both routing pages: one height, so the content below starts at the same
/// place on each page (the Mix 1/Mix 2 control was taller than the buttons;
/// owner, 2026-12-17).
enum PageToolbarRow {
    static let height: CGFloat = 24
}

/// The height of the page area below the toolbar row, for a rack that fills
/// it. Measured from a layer the strips cannot size, and handed down through
/// the environment so only `ViewportMinHeight` reads it: a GeometryReader, or
/// page state, rebuilt every strip on each frame of a window resize (the
/// sidebar sliding, a title-bar zoom), which made both sluggish on the Mixer,
/// Input and Output pages (owner, 2026-12-17).
struct ViewportReader<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @State private var height: CGFloat = 0

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .overlay(alignment: .topLeading) {
                content().environment(\.viewportHeight, height)
            }
    }
}

/// A minimum height worked out from the `ViewportReader` height.
struct ViewportMinHeight: ViewModifier {
    @Environment(\.viewportHeight) private var height
    let minHeight: (CGFloat) -> CGFloat

    func body(content: Content) -> some View {
        content.frame(minHeight: minHeight(height), alignment: .top)
    }
}

extension EnvironmentValues {
    @Entry var viewportHeight: CGFloat = 0
}

/// The corner radius of the channel strip racks, also used for the outer
/// corners of the routing grid headers (owner, 2026-12-17).
/// Section titles on the Speaker/Headphone and DIGITAL panel: a step above
/// the small grey item labels ("SPDIF Coax 1-2 Mirrors") they head
/// (owner, 2026-12-17).
enum ControlPanelTitle {
    static let font = Font.system(size: 10, weight: .semibold)
    static let color = Color.primary.opacity(0.8)
}

enum ChannelRackStyle {
    static let cornerRadius: CGFloat = 6
    /// The space between groups of strips and the outlined sections: the
    /// strips' own inner horizontal padding.
    static let groupGap: CGFloat = 5
    /// Space on either side of the Speaker/Headphone and DIGITAL panel: the
    /// page's edge margin and the panel's own inner margin, so the page has
    /// one spacing (owner, 2026-12-17: 12 looked wide).
    static let sectionGap: CGFloat = 9
}

extension Notification.Name {
    /// A knob opened its value for typing; any other knob's field closes.
    static let rotaryKnobBeganEditing = Notification.Name("RotaryKnobBeganEditing")
}

extension View {
    /// A field for typing a level or a short name. macOS 26 opened its Writing
    /// Tools or suggestions panel, empty, under a knob's type-in field as the
    /// value was selected (owner, 2026-12-20: "flashed the empty white
    /// popup"); neither has anything to offer here.
    func plainValueEntry() -> some View {
        writingToolsBehavior(.disabled)
            .autocorrectionDisabled()
    }
}
