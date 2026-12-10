import Foundation
import MaestroCore

extension AppState {
    var port2RoutingCaption: String? {
        guard port2ConverterSection != nil else { return nil }
        if !mixedPort2ConverterRouting {
            return "Maestro shows these channels on the Input and Output pages. They are not in the routing pages yet."
        }
        return "Maestro shows these channels in the Port 2 group on the Input Routing and Output Routing pages."
    }

    /// Keep the separate read-only meter bank aligned with topology changes.
    /// A changed section starts silent, and a disconnected section has no rows
    /// or retained levels.
    func syncPort2ConverterMeterLevels() {
        let section = port2ConverterSection
        if section != port2ConverterMeterSection {
            port2ConverterMeterSection = section
            port2ConverterInputMeterLevels = Array(repeating: -60.0, count: section?.inputs.count ?? 0)
            port2ConverterOutputMeterLevels = Array(repeating: -60.0, count: section?.outputs.count ?? 0)
        }
        let mixerCount = port2ConverterMixerChannels.count
        let signature = converterSystem?.routingSignature
        if mixerCount != port2ConverterMixerMeterLevels.count || signature != port2ConverterMeterSignature {
            port2ConverterMeterSignature = signature
            port2ConverterMixerMeterLevels = Array(repeating: -60.0, count: mixerCount)
            port2ConverterMixerPeakHold = Array(repeating: -60.0, count: mixerCount)
        }
    }

    func updatePort2ConverterCardMeters(_ words: [UInt32]) {
        let level: (Int) -> Double = { index in
            guard words.indices.contains(index) else { return -60.0 }
            return MeterReading.card(word: words[index]).level
        }
        let channels = port2ConverterMixerChannels
        if !channels.isEmpty {
            port2ConverterMixerMeterLevels = smoothMeterLevels(
                \.port2ConverterMixerMeterLevels,
                raw: channels.map { $0.meterWord.map(level) ?? -60.0 })
        }
        if let section = port2ConverterSection {
            port2ConverterInputMeterLevels = smoothMeterLevels(
                \.port2ConverterInputMeterLevels,
                raw: section.inputs.map { level($0.meterWord) })
            let routedOutputWords: [Int?]
            if let layout = converterRoutingLayout {
                let sources = layout.outputSources(converterRoutingEdits)
                routedOutputWords = layout.outputs.map { sources[$0.bus] }
            } else {
                routedOutputWords = section.outputs.map { $0.meterWord }
            }
            port2ConverterOutputMeterLevels = smoothMeterLevels(
                \.port2ConverterOutputMeterLevels,
                raw: routedOutputWords.map { $0.map(level) ?? -60.0 })
        }
    }

    /// Core Audio peaks are indexed by the 0-based host channel, while the
    /// section stores the driver's 1-based channel number for display.
    func updatePort2ConverterSoftwareMeters(inputPeaks: [Float]?, outputPeaks: [Float]?) {
        func level(_ index: Int, from peaks: [Float]) -> Double {
            guard peaks.indices.contains(index) else { return -60.0 }
            let peak = peaks[index]
            return (peak.isNaN || peak.isInfinite || peak < -60.0) ? -60.0 : Double(peak)
        }
        if let inputPeaks {
            port2ConverterMixerMeterLevels = smoothMeterLevels(
                \.port2ConverterMixerMeterLevels,
                raw: port2ConverterMixerChannels.map { level($0.hostChannel ?? -1, from: inputPeaks) })
            if let section = port2ConverterSection {
                port2ConverterInputMeterLevels = smoothMeterLevels(
                    \.port2ConverterInputMeterLevels,
                    raw: section.inputs.map { level($0.hostChannel - 1, from: inputPeaks) })
            }
        }
        if let section = port2ConverterSection, let outputPeaks {
            let outputIndices: [Int?]
            if let layout = converterRoutingLayout {
                let sources = layout.outputSources(converterRoutingEdits)
                outputIndices = layout.outputs.map { source in
                    guard let slot = sources[source.bus], slot >= ConverterRouting.pciOutBase,
                          slot < ConverterRouting.mixerOutBase else { return nil }
                    return slot - ConverterRouting.pciOutBase
                }
            } else {
                outputIndices = section.outputs.map { $0.hostChannel - 1 }
            }
            port2ConverterOutputMeterLevels = smoothMeterLevels(
                \.port2ConverterOutputMeterLevels,
                raw: outputIndices.map { $0.map { level($0, from: outputPeaks) } ?? -60.0 })
        }
    }
}
