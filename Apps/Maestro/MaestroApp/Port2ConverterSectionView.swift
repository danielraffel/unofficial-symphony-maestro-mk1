import SwiftUI
import MaestroCore

struct ConverterUnitLabelColumn: View {
    let range: ConverterSystem.UnitChannelRange
    let input: Bool
    var matchHeight = RackHeight.natural
    var isFirst = false
    var fold: ConverterFold?

    var body: some View {
        ConverterUnitPanel(title: "Unit \(range.prefix) · Port \(range.unit.port + 1)", model: range.unit.modelName,
                           channels: "\(input ? "DAW inputs" : "DAW outputs") \(range.rangeText)",
                           matchHeight: matchHeight, isFirst: isFirst, fold: fold)
    }
}

/// What a converter is and which DAW channels it carries, in the same panel as
/// the Speaker and Digital columns (owner, 2026-12-22).
struct ConverterUnitPanel: View {
    /// A converter strip's height, for a page that opens with every converter
    /// folded and so has no strip to measure.
    static let stripHeight: CGFloat = 260
    /// The same for a Symphony I/O's strip, trims hidden, which has its level
    /// menus and Over light too.
    static func symphonyStripHeight(input: Bool, trims: Bool = false, preampRows: Bool = false) -> CGFloat {
        (input ? 323 : 302) + (trims ? 25 : 0) + (preampRows ? 97 : 0)
    }
    /// What 16 folded meters take: 5 pt each and 1.5 pt between them.
    static let width: CGFloat = 102.5
    /// The panel's three lines, and a folded row's meters.
    static let foldedRowHeight: CGFloat = 64

    let title: String
    let model: String
    let channels: String
    var matchHeight = RackHeight.natural
    var isFirst = false
    /// Nil where there is nothing to fold.
    var fold: ConverterFold?

    private var isFolded: Bool { fold?.isFolded == true }
    private var height: RackHeight {
        if isFolded, fold?.isStacked == true { return .fixed(Self.foldedRowHeight) }
        return matchHeight == .natural && isFolded ? .fixed(Self.stripHeight) : matchHeight
    }

    var body: some View {
        if let fold, fold.isFolded, fold.isStacked { line(fold) } else { panel }
    }

    /// A folded converter's row when stacked: the same panel, shorter, then its
    /// meters on a card the size of the first strip, so every row keeps one
    /// left column and the strips' grid (owner, 2026-12-22).
    private func line(_ fold: ConverterFold) -> some View {
        HStack(spacing: 0) {
            panel
            ConverterFoldedMeters(fold: fold)
                // One strip wide, or two for a Symphony I/O's 32 channels.
                .frame(width: ChannelStripStandard.width * CGFloat(max(1, (fold.levels.count + 15) / 16)))
                .frame(maxHeight: .infinity)
                .channelRackCard()
                .rackCardRounding(leading: true, trailing: true)
            ConverterOverBadge(fold: fold).padding(.leading, 10)
        }
        .frame(height: Self.foldedRowHeight)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let fold {
                ConverterFoldTitle(title: title, fold: fold)
            } else {
                Text(title)
                    .font(ControlPanelTitle.font)
                    .foregroundStyle(ControlPanelTitle.color)
                    .lineLimit(1)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(model)
                Text(channels)
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if let fold, isFolded, !fold.isStacked {
                Spacer(minLength: 0)
                ConverterOverBadge(fold: fold)
                ConverterFoldedMeters(fold: fold)
                    .padding(.bottom, 4) // 10 pt, as at the sides
            }
        }
        // As the Digital column: the same title, edges and insets.
        .frame(width: Self.width, alignment: .leading)
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .rackHeight(height)
        .rackSectionOutline(leadingGap: !isFirst)
    }
}

/// Read-only strips for converters on port 2 behind a Symphony I/O: a label
/// column like the page's DIGITAL column, then one stereo pair strip per two
/// channels, drawn with the same view as the Symphony's digital pairs so they
/// line up with the rest of the row. There is nothing to set on them.
struct Port2ConverterSectionView: View {
    enum Direction {
        case input
        case output
    }

    let section: Port2ConverterSection
    let direction: Direction
    let display: ConverterDisplay
    /// Every unit on the page, the Symphony I/O included, for folding.
    let foldIDs: [String]
    /// One row for each converter, for a container that stacks them.
    var isStacked = false
    /// The Symphony I/O's part ends in a panel, which leaves the gap.
    var followsPanel = false
    /// Read only as the meters draw (`LevelReading`).
    let levels: @MainActor () -> [Double]
    /// The analog strips' height, so the pair strips match the row.
    var matchHeight = RackHeight.natural
    var showZoneColoring: Bool = false
    /// The page's Clear Meters action. Passing it gives these strips the same
    /// over-indicator lane, and so the same scale position, as the AES strips.
    var onClear: (() -> Void)?

    private var channels: [Port2ConverterSection.Channel] {
        direction == .input ? section.inputs : section.outputs
    }

    private var unitGroups: [[Port2ConverterSection.Channel]] {
        let grouped = Dictionary(grouping: channels, by: \.unitIndex)
        return grouped.keys.sorted().compactMap { grouped[$0] }
    }

    private func reading(_ index: Int?) -> LevelReading {
        guard let index else { return { (-60, -60) } }
        return { [levels] in
            let levels = levels()
            return (levels.indices.contains(index) ? levels[index] : -60, -60)
        }
    }

    var body: some View {
        let groups = unitGroups
        if isStacked {
            ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                HStack(alignment: .top, spacing: 0) { unit(group, index, groups) }
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(section.title)
            }
        } else if !groups.isEmpty {
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.offset) { index, group in unit(group, index, groups) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(section.title)
        }
    }

    @ViewBuilder private func unit(_ group: [Port2ConverterSection.Channel], _ index: Int,
                                   _ groups: [[Port2ConverterSection.Channel]]) -> some View {
        let first = group.first?.unitIndex ?? 0
        let offset = channels.firstIndex(where: { $0.unitIndex == first }) ?? 0
        let firstHost = group.first?.hostChannel ?? 0
        let lastHost = group.last?.hostChannel ?? firstHost
        let fold = ConverterFold(id: section.foldID(first), page: foldIDs, display: display,
                                 levels: group.indices.map { reading(offset + $0) },
                                 onClear: onClear, showZoneColoring: showZoneColoring, isStacked: isStacked, noun: "unit")
        let noun = direction == .input ? "DAW inputs" : "DAW outputs"
        // A folded one before it already leaves the gap.
        let followsPanel = index == 0 ? followsPanel
            : display.isFolded(section.foldID(groups[index - 1].first?.unitIndex ?? 0), page: foldIDs)
        ConverterUnitPanel(
            title: "Unit \(section.letter(first)) · Port 2",
            model: section.model(first),
            channels: firstHost == lastHost ? "\(noun) \(firstHost)" : "\(noun) \(firstHost)–\(lastHost)",
            matchHeight: matchHeight,
            isFirst: isStacked || followsPanel,
            fold: fold)
            .pinnedToPageEdge(isStacked)

        if fold?.isFolded != true {
            ForEach(Array(stride(from: 0, to: group.count, by: 2)), id: \.self) { local in
                let left = offset + local
                if local > 0 { RackDivider() }
                ADATStereoPairView(
                    label: local + 1 < group.count
                        ? CardLayout.stereoName(left: channels[left].name, right: channels[left + 1].name)
                        : channels[left].name,
                    left: reading(left),
                    right: reading(local + 1 < group.count ? left + 1 : nil),
                    matchHeight: matchHeight,
                    alignInputMeter: direction == .input,
                    alignOutputMeter: direction == .output,
                    showZoneColoring: showZoneColoring,
                    onClear: onClear)
                .rackCardRounding(leading: local == 0,
                                  trailing: local + 2 >= group.count && (isStacked || group.last != channels.last))
            }
        }
    }
}
