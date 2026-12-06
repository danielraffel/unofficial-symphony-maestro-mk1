import Foundation
import MaestroCore

extension AppState {
    /// Keep the separate read-only meter bank aligned with topology changes.
    /// A changed section starts silent, and a disconnected section has no rows
    /// or retained levels.
    func syncPort2ConverterMeterLevels() {
        let section = port2ConverterSection
        guard section != port2ConverterMeterSection else { return }
        port2ConverterMeterSection = section
        port2ConverterInputMeterLevels = section.map {
            Array(repeating: -60.0, count: $0.inputs.count)
        } ?? []
        port2ConverterOutputMeterLevels = section.map {
            Array(repeating: -60.0, count: $0.outputs.count)
        } ?? []
    }

    func updatePort2ConverterCardMeters(_ words: [UInt32]) {
        guard let section = port2ConverterSection else { return }
        let level: (Int) -> Double = { index in
            guard words.indices.contains(index) else { return -60.0 }
            return MeterReading.card(word: words[index]).level
        }
        port2ConverterInputMeterLevels = smoothMeterLevels(
            port2ConverterInputMeterLevels,
            raw: section.inputs.map { level($0.meterWord) })
        port2ConverterOutputMeterLevels = smoothMeterLevels(
            port2ConverterOutputMeterLevels,
            raw: section.outputs.map { level($0.meterWord) })
    }

    /// Core Audio peaks are indexed by the 0-based host channel, while the
    /// section stores the driver's 1-based channel number for display.
    func updatePort2ConverterSoftwareMeters(inputPeaks: [Float]?, outputPeaks: [Float]?) {
        guard let section = port2ConverterSection else { return }
        func level(_ hostChannel: Int, from peaks: [Float]?) -> Double {
            guard let peaks, peaks.indices.contains(hostChannel - 1) else { return -60.0 }
            let peak = peaks[hostChannel - 1]
            return (peak.isNaN || peak.isInfinite || peak < -60.0) ? -60.0 : Double(peak)
        }
        if let inputPeaks {
            port2ConverterInputMeterLevels = smoothMeterLevels(
                port2ConverterInputMeterLevels,
                raw: section.inputs.map { level($0.hostChannel, from: inputPeaks) })
        }
        if let outputPeaks {
            port2ConverterOutputMeterLevels = smoothMeterLevels(
                port2ConverterOutputMeterLevels,
                raw: section.outputs.map { level($0.hostChannel, from: outputPeaks) })
        }
    }
}
