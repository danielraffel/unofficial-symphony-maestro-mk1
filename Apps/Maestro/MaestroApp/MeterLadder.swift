import AppKit
import MaestroCore
import Observation
import SwiftUI

/// What a meter shows, read when the meter draws and not before.
///
/// Read levels only inside this closure. A level read in a view's body makes
/// SwiftUI rebuild and lay out that view at every meter update (about 20 a
/// second), which was nearly all of a page's cost while audio played.
typealias LevelReading = @MainActor () -> (level: Double, peak: Double)

/// The lights of one meter. It follows its levels by itself and swaps one
/// ready-made picture, so a meter update runs no SwiftUI layout.
struct MeterLadder: NSViewRepresentable {
    let read: LevelReading
    let style: MeterLadderStyle

    func makeNSView(context: Context) -> MeterLadderNSView { MeterLadderNSView(read: read, style: style) }

    func updateNSView(_ view: MeterLadderNSView, context: Context) {
        // Never call `read` here: SwiftUI tracks what this method reads and
        // would call it again at every level change.
        view.read = read
        view.style = style
        view.needsDisplay = true
        MeterRefresh.shared.schedule()
    }
}

struct MeterLadderStyle: Hashable {
    let rangeDB: Double
    let segmentCount: Int
    let width: CGFloat
    let segmentHeight: CGFloat
    let segmentGap: CGFloat
    let showZoneColoring: Bool

    var scale: MeterScale { MeterScale(rangeDB: rangeDB, segmentCount: segmentCount) }
    var segmentCornerRadius: CGFloat { segmentHeight < 5 ? 0.5 : 1 }
    var height: CGFloat { CGFloat(segmentCount) * (segmentHeight + segmentGap) - segmentGap }
}

/// A view that shows a level as a ready-made picture and is redrawn by
/// `MeterRefresh`. A subclass decides which picture.
class MeterLevelNSView: NSView {
    var read: LevelReading
    private(set) var levels: (level: Double, peak: Double) = (-60, -60)
    /// Light or dark, with or without Increase Contrast.
    private(set) var look = NSAppearance.Name.aqua
    /// The picture. Nothing about it is animated.
    let picture = CALayer()

    init(read: @escaping LevelReading) {
        self.read = read
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        picture.contentsGravity = .topLeft
        picture.actions = ["contents", "contentsScale", "bounds", "position"]
            .reduce(into: [:]) { $0[$1] = NSNull() }
        layer?.addSublayer(picture)
        setAccessibilityElement(false)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    /// Clicks and tooltips belong to the SwiftUI views around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLook()
        if window != nil { MeterRefresh.shared.add(self) } else { MeterRefresh.shared.remove(self) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLook()
        needsDisplay = true
    }

    private func updateLook() {
        look = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                                    .accessibilityHighContrastDarkAqua]) ?? .aqua
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        if picture.frame != bounds { picture.frame = bounds; needsDisplay = true }
    }

    /// First picture, and after a change of size, colours or screen. Shows the
    /// last levels again: AppKit follows whatever is read here and would draw
    /// the view a second time at every level change.
    override func updateLayer() {
        updateLook()
        show()
    }

    func refresh() {
        levels = read()
        show()
    }

    private func show() {
        guard let window else { return }
        showPicture(pixels: window.backingScaleFactor)
    }

    /// Puts the picture for `levels` in the layer, if it is not there already.
    func showPicture(pixels: CGFloat) {}
}

final class MeterLadderNSView: MeterLevelNSView {
    var style: MeterLadderStyle { didSet { if style != oldValue { scale = style.scale } } }
    private var scale: MeterScale
    private var shown: MeterPicture?

    init(read: @escaping LevelReading, style: MeterLadderStyle) {
        self.style = style
        scale = style.scale
        super.init(read: read)
    }

    override func showPicture(pixels: CGFloat) {
        let (level, peak) = levels
        let lit = (0..<scale.segmentCount).prefix { level >= scale.dBForSegment($0) }.count
        let held = peak > -60 ? scale.peakSegment(forDB: peak) : nil
        let wanted = MeterPicture(style: style, lit: lit, peak: held.flatMap { $0 < lit ? nil : $0 },
                                  look: look, pixels: pixels)
        guard wanted != shown else { return }
        shown = wanted
        picture.contentsScale = pixels
        picture.contents = wanted.image()
    }
}

/// A strip's meter level as a number, in tenths of a dB. Like the lights, it
/// follows its level by itself.
struct MeterLevelReadout: View {
    let read: LevelReading

    var body: some View {
        // The box takes its height from fixed text and the live number is laid
        // over it.
        Text("0")
            .font(ReadoutType.meter)
            .lineLimit(1)
            .hidden()
            .frame(maxWidth: .infinity)
            .overlay { MeterNumber(read: read) }
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4).fill(RackPalette.well))
    }
}

private struct MeterNumber: NSViewRepresentable {
    let read: LevelReading

    func makeNSView(context: Context) -> MeterNumberNSView { MeterNumberNSView(read: read) }

    func updateNSView(_ view: MeterNumberNSView, context: Context) {
        view.read = read   // never call it here, see `MeterLadder`
        MeterRefresh.shared.schedule()
    }
}

final class MeterNumberNSView: MeterLevelNSView {
    private var shown: MeterNumberPicture?

    override init(read: @escaping LevelReading) {
        super.init(read: read)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    static func text(_ level: Double) -> String { String(format: "%.1f", level) }

    override func accessibilityValue() -> Any? { Self.text(levels.level) }

    override func showPicture(pixels: CGFloat) {
        let wanted = MeterNumberPicture(text: Self.text(levels.level), size: bounds.size, look: look, pixels: pixels)
        guard wanted != shown else { return }
        shown = wanted
        picture.contentsScale = pixels
        picture.contents = wanted.image()
    }
}

/// Redraws every meter on screen once per change of the levels, however many
/// level banks changed.
@MainActor final class MeterRefresh {
    static let shared = MeterRefresh()

    private let meters = NSHashTable<MeterLevelNSView>.weakObjects()
    private var isScheduled = false
    private var generation = 0

    func add(_ meter: MeterLevelNSView) { meters.add(meter); schedule() }
    func remove(_ meter: MeterLevelNSView) { meters.remove(meter); schedule() }

    /// Soon, once, however many meters ask.
    func schedule() {
        guard !isScheduled else { return }
        isScheduled = true
        DispatchQueue.main.async { MainActor.assumeIsolated { self.run() } }
    }

    private func run() {
        isScheduled = false
        generation &+= 1
        let current = generation
        withObservationTracking {
            for meter in meters.allObjects { meter.refresh() }
        } onChange: {
            // Called before the new value is stored, so read it a turn later.
            // The main queue also runs while a menu is open or a page scrolls.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if self.generation == current { self.run() } }
            }
        }
    }
}

/// A drawn state that every meter showing the same thing shares.
private protocol SharedMeterPicture: Hashable {
    var size: CGSize { get }
    var pixels: CGFloat { get }
    var look: NSAppearance.Name { get }
    /// Draws at the top left, y down, in points.
    @MainActor func draw(in context: CGContext)
}

@MainActor private enum MeterPictures {
    final class Key: NSObject {
        let picture: AnyHashable
        init(_ picture: AnyHashable) { self.picture = picture }
        override var hash: Int { picture.hashValue }
        override func isEqual(_ other: Any?) -> Bool { (other as? Key)?.picture == picture }
    }

    static let cache: NSCache<Key, CGImage> = {
        let cache = NSCache<Key, CGImage>()
        cache.totalCostLimit = 24 << 20
        return cache
    }()
}

extension SharedMeterPicture {
    @MainActor func image() -> CGImage? {
        let key = MeterPictures.Key(AnyHashable(self))
        if let image = MeterPictures.cache.object(forKey: key) { return image }
        let wide = Int((size.width * pixels).rounded(.up)), high = Int((size.height * pixels).rounded(.up))
        guard wide > 0, high > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.translateBy(x: 0, y: CGFloat(high))
        context.scaleBy(x: pixels, y: -pixels)
        NSAppearance(named: look)?.performAsCurrentDrawingAppearance { draw(in: context) }
        guard let image = context.makeImage() else { return nil }
        MeterPictures.cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

private struct MeterPicture: SharedMeterPicture {
    let style: MeterLadderStyle
    let lit: Int
    /// The held peak, when it is above the lit segments.
    let peak: Int?
    let look: NSAppearance.Name
    let pixels: CGFloat
    var size: CGSize { CGSize(width: style.width, height: style.height) }

    func draw(in context: CGContext) {
        let scale = style.scale
        for i in 0..<style.segmentCount {
            let row = CGFloat(style.segmentCount - 1 - i)
            let segment = CGRect(x: 0, y: row * (style.segmentHeight + style.segmentGap),
                                 width: style.width, height: style.segmentHeight)
            let color = i < lit || peak == i ? MeterColors.lit(scale.dBForSegment(i))
                : MeterColors.unlit(scale.dBForSegment(i), zones: style.showZoneColoring)
            context.setAlpha(peak == i ? 0.7 : 1)
            context.setFillColor(NSColor(color).cgColor)
            context.addPath(RoundedRectangle(cornerRadius: style.segmentCornerRadius).path(in: segment).cgPath)
            context.fillPath()
        }
    }
}

private struct MeterNumberPicture: SharedMeterPicture {
    let text: String
    let size: CGSize
    let look: NSAppearance.Name
    let pixels: CGFloat

    /// `ReadoutType.meter`.
    @MainActor private static let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

    func draw(in context: CGContext) {
        let label = NSAttributedString(string: text, attributes: [
            .font: Self.font, .foregroundColor: NSColor.secondaryLabelColor])
        let box = label.size()
        func snapped(_ value: CGFloat) -> CGFloat { (value * pixels).rounded() / pixels }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        label.draw(at: CGPoint(x: snapped((size.width - box.width) / 2), y: snapped((size.height - box.height) / 2)))
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// The colour of a meter segment, from the level it stands for.
@MainActor enum MeterColors {
    static func lit(_ db: Double) -> Color {
        if db >= -1 { return RackPalette.meterClip }
        if db >= -6 { return RackPalette.meterHot }
        if db >= -12 { return RackPalette.meterWarm }
        return RackPalette.meterNormal
    }

    private static let unlitZones: [Color] = [0xE5483A, 0xF0952E, 0xE8CF3A, 0x3CC85A].map(RackPalette.unlit(zone:))

    /// Meter Zone Coloring on: the unlit grey with a trace of the zone;
    /// off: the plain unlit grey.
    static func unlit(_ db: Double, zones: Bool) -> Color {
        guard zones else { return RackPalette.unlit }
        if db >= -1 { return unlitZones[0] }
        if db >= -6 { return unlitZones[1] }
        if db >= -12 { return unlitZones[2] }
        return unlitZones[3]
    }
}
