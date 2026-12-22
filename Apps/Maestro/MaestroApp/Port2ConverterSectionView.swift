import SwiftUI
import MaestroCore

struct ConverterUnitLabelColumn: View {
    let range: ConverterSystem.UnitChannelRange
    let input: Bool
    var matchHeight: CGFloat?
    var isFirst = false

    var body: some View {
        ConverterUnitPanel(title: "Unit \(range.prefix) · Port \(range.unit.port + 1)", model: range.unit.modelName,
                           channels: "\(input ? "DAW inputs" : "DAW outputs") \(range.rangeText)",
                           matchHeight: matchHeight, isFirst: isFirst)
    }
}

/// What a converter is and which DAW channels it carries, in the same panel as
/// the Speaker and Digital columns (owner, 2026-12-22).
private struct ConverterUnitPanel: View {
    let title: String
    let model: String
    let channels: String
    var matchHeight: CGFloat?
    var isFirst = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(ControlPanelTitle.font)
                .foregroundStyle(ControlPanelTitle.color)
                .lineLimit(1)
            VStack(alignment: .leading, spacing: 4) {
                Text(model)
                Text(channels)
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        // As the Digital column: the same title, edges and insets.
        .frame(width: 100, alignment: .leading)
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .frame(height: matchHeight, alignment: .top)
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
    /// Read only as the meters draw (`LevelReading`).
    let levels: @MainActor () -> [Double]
    /// The analog strips' height, so the pair strips match the row.
    var matchHeight: CGFloat? = nil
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
        if !channels.isEmpty {
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(unitGroups.enumerated()), id: \.offset) { _, group in
                    let first = group.first?.unitIndex ?? 0
                    let offset = channels.firstIndex(where: { $0.unitIndex == first }) ?? 0
                    let firstHost = group.first?.hostChannel ?? 0
                    let lastHost = group.last?.hostChannel ?? firstHost
                    let noun = direction == .input ? "DAW inputs" : "DAW outputs"
                    ConverterUnitPanel(
                        title: "Unit \(Character(UnicodeScalar(65 + first + 1)!)) · Port 2",
                        model: section.units.indices.contains(first) ? section.units[first] : "Converter",
                        channels: firstHost == lastHost ? "\(noun) \(firstHost)" : "\(noun) \(firstHost)–\(lastHost)",
                        matchHeight: matchHeight)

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
                                          trailing: local + 2 >= group.count && group.last != channels.last)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(section.title)
        }
    }
}
