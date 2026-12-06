import SwiftUI
import MaestroCore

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
    let levels: [Double]
    /// The analog strips' height, so the pair strips match the row.
    var matchHeight: CGFloat? = nil
    var showZoneColoring: Bool = false
    /// The page's Clear Meters action. Passing it gives these strips the same
    /// over-indicator lane, and so the same scale position, as the AES strips.
    var onClear: (() -> Void)?

    private var channels: [Port2ConverterSection.Channel] {
        direction == .input ? section.inputs : section.outputs
    }

    /// "DAW inputs 33–48": where these channels are in an audio app.
    private var hostRange: String {
        guard let first = channels.first?.hostChannel, let last = channels.last?.hostChannel else { return "" }
        let noun = direction == .input ? "DAW inputs" : "DAW outputs"
        return first == last ? "\(noun) \(first)" : "\(noun) \(first)–\(last)"
    }

    private func level(_ index: Int) -> Double {
        levels.indices.contains(index) ? levels[index] : -60
    }

    var body: some View {
        if !channels.isEmpty {
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 8) {
                    Text("PORT 2")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.primary.opacity(0.08))
                        )
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(section.units.enumerated()), id: \.offset) { _, unit in
                            Text(unit)
                        }
                        Text(hostRange)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 96)
                .padding(.vertical, 4)
                .padding(.horizontal, 5)
                .frame(height: matchHeight, alignment: .top)

                ForEach(Array(stride(from: 0, to: channels.count, by: 2)), id: \.self) { left in
                    Divider()
                        .opacity(0.4)
                    ADATStereoPairView(
                        label: left + 1 < channels.count
                            ? CardLayout.stereoName(left: channels[left].name, right: channels[left + 1].name)
                            : channels[left].name,
                        leftLevel: level(left),
                        rightLevel: left + 1 < channels.count ? level(left + 1) : -60,
                        matchHeight: matchHeight,
                        alignInputMeter: direction == .input,
                        alignOutputMeter: direction == .output,
                        showZoneColoring: showZoneColoring,
                        onClear: onClear
                    )
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(section.title)
        }
    }
}
